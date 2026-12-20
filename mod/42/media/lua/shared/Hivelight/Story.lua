-- Story: makes the log read like a book (verbose log only, local players only).
--   [player]   what the player changed: invisible/ghost/god mode, game speed, building entered or left,
--              teleport, vehicle, death
--   [scene]    every SCENE_MS: where the player is and what they do, and every zombie around them
--              by what it is doing, with the nearest awake one
--   [chapter]  at every phase change: what happened during the phase (brain decisions, walks, wakes,
--              awake zombies on the street) and the PROBLEMS found, then how the new phase starts
-- Watch reports street zombies here (Story.noteStreet) so a chapter can say how many there were.

require "Hivelight/Core"
require "Hivelight/Config"
require "Hivelight/Bus"
require "Hivelight/State"
local H = Hivelight
local Bus = H.Bus

local Story = {
    SCENE_MS = 10000,
    PLAYER_MS = 1000,
    AROUND = 35,                -- tiles around the player the scene describes
    TELEPORT_TILES = 25,        -- moved more than this in PLAYER_MS: a teleport
    TELEPORT_TILES_DRIVING = 60, -- the same, both times in a car (120 km/h is ~34 tiles a second)
    phaseStartReal = nil,
    phaseStartClock = nil,
    street = {},                -- this phase: zombie key -> reason, awake on the street near a player by day
    streetMaxSeen = 0,
    players = {},               -- player key -> last known flags
}
H.Story = Story

local function clock()
    local gt = getGameTime()
    return gt and string.format("%02d:%02d", gt:getHour(), gt:getMinutes()) or "--:--"
end

local function localPlayers()
    local out = {}
    if isServer() then return out end
    local list = IsoPlayer.getPlayers()
    if not list then return out end
    for i = 0, list:size() - 1 do
        local p = list:get(i)
        if p then out[#out + 1] = p end
    end
    return out
end

local function whereText(p)
    local sq = p:getCurrentSquare()
    if not sq then return "nowhere (not loaded)" end
    local b = sq:getBuilding()
    if not b then return "outdoors" end
    local room = sq:getRoom()
    local def = b:getDef()
    return "INDOORS, room '" .. tostring(room and room:getName() or "?") .. "' of building "
        .. tostring(def and def:getIDString() or "?")
end

local function moveText(p)
    if p:getVehicle() then return "in a vehicle" end
    if p:isSprinting() then return "sprinting" end
    if p:isRunning() then return "running" end
    if p:isSneaking() then return "sneaking" end
    if p:isPlayerMoving() then return "walking" end
    return "standing"
end

local function flagsText(p)
    local f = {}
    if p:isInvisible() then f[#f + 1] = "INVISIBLE" end
    if p:isGhostMode() then f[#f + 1] = "GHOST" end
    if p:isGodMod() then f[#f + 1] = "GOD" end
    return #f > 0 and table.concat(f, " ") or "normal"
end

local function lightText(p)
    local item = p:getActiveLightItem()
    if not item then return "off" end
    return string.format("%s (%s, distance %.0f, strength %.2f)", tostring(item:getDisplayName()),
        p:isTorchCone() and "cone" or "all around", p:getLightDistance() or 0, p:getTorchStrength() or 0)
end

-- Player events -----------------------------------------------------------------------------------

local lastPlayerCheck = 0
local function checkPlayers()
    local now = getTimestampMs()
    if now - lastPlayerCheck < Story.PLAYER_MS then return end
    lastPlayerCheck = now
    for _, p in ipairs(localPlayers()) do
        local key = tostring(p:getPlayerNum())
        local sq = p:getCurrentSquare()
        local b = sq and sq:getBuilding()
        local def = b and b:getDef()
        local cur = {
            flags = flagsText(p),
            speed = tostring(getGameSpeed()),
            building = def and def:getIDString() or nil,
            vehicle = p:getVehicle() ~= nil,
            light = lightText(p),
            dead = p:isDead(),
            x = p:getX(), y = p:getY(),
        }
        local old = Story.players[key]
        local name = tostring(p:getUsername())
        if not old then
            H.info("player", string.format("%s appears at %.0f,%.0f,%d, %s, mode %s, game speed %s", name, p:getX(), p:getY(),
                math.floor(p:getZ()), whereText(p), cur.flags, cur.speed))
        else
            if old.flags ~= cur.flags then H.info("player", name .. " mode: " .. old.flags .. " -> " .. cur.flags) end
            if old.light ~= cur.light then H.info("player", name .. " light: " .. old.light .. " -> " .. cur.light) end
            if old.speed ~= cur.speed then H.info("player", "game speed " .. old.speed .. " -> " .. cur.speed) end
            if old.building ~= cur.building then
                H.info("player", name .. (cur.building and (" entered " .. whereText(p)) or (" went outdoors (left building " .. tostring(old.building) .. ")"))
                    .. string.format(" at %.0f,%.0f,%d", p:getX(), p:getY(), math.floor(p:getZ())))
            end
            if old.vehicle ~= cur.vehicle then H.info("player", name .. (cur.vehicle and " got into a vehicle" or " got out of a vehicle")) end
            if cur.dead and not old.dead then H.info("player", name .. " DIED") end
            local jump = math.sqrt((cur.x - old.x) ^ 2 + (cur.y - old.y) ^ 2)
            -- a car does up to ~34 tiles a second (test 45: 403 false "teleports" on a drive at 120 km/h)
            local limit = (cur.vehicle and old.vehicle) and Story.TELEPORT_TILES_DRIVING or Story.TELEPORT_TILES
            if jump > limit then
                H.info("player", string.format("%s moved %.0f tiles in %.0f s (teleport?): %.0f,%.0f -> %.0f,%.0f", name, jump,
                    Story.PLAYER_MS / 1000, old.x, old.y, cur.x, cur.y))
            end
        end
        Story.players[key] = cur
    end
end

-- Scene -------------------------------------------------------------------------------------------

local function zombieActivity(z)
    local d = z:getModData().Hivelight
    if z:getTarget() then return "CHASING" end
    if z:isUseless() then return "asleep" end
    if H.Zombies and H.Zombies.homing[z] then
        return (d and d.state == "leaving") and "walking out" or "walking to a nest"
    end
    if d and d.woken then return "woken (" .. d.woken .. ")" end
    if d and d.state == "roam" then return "roaming (night)" end
    if d and d.state == "wander" then return "wandering by day" end
    if d then return "awake, " .. tostring(d.state) end
    return "awake, not handled yet"
end

local function scene()
    local cell = getCell()
    if not cell then return end
    local list = cell:getZombieList()
    for _, p in ipairs(localPlayers()) do
        local px, py, pnum = p:getX(), p:getY(), p:getPlayerNum()
        local groups, inView, total = {}, 0, 0
        local nearest, nearestD
        for i = 0, list:size() - 1 do
            local z = list:get(i)
            local dist = math.sqrt((z:getX() - px) ^ 2 + (z:getY() - py) ^ 2)
            if dist <= Story.AROUND and not z:isDead() and (not H.Brain or H.Brain.isManaged(z)) then
                total = total + 1
                local sq = z:getCurrentSquare()
                local where = (sq and sq:getBuilding()) and "in" or "out"
                local act = zombieActivity(z)
                local k = act .. " " .. where
                groups[k] = (groups[k] or 0) + 1
                local seen = sq and (sq:isSeen(pnum) or sq:isCouldSee(pnum))
                if seen and not z:isUseless() then inView = inView + 1 end
                if not z:isUseless() and (not nearestD or dist < nearestD) then nearest, nearestD = z, dist end
            end
        end
        local parts = {}
        for k, v in pairs(groups) do parts[#parts + 1] = k .. " " .. v end
        table.sort(parts)
        H.debug("scene", string.format("%s at %.0f,%.0f,%d %s, %s, mode %s | within %d tiles: %d zombies%s | awake in view %d%s",
            tostring(p:getUsername()), px, py, math.floor(p:getZ()), whereText(p), moveText(p), flagsText(p),
            Story.AROUND, total, #parts > 0 and (" (" .. table.concat(parts, ", ") .. ")") or "", inView,
            nearest and string.format(" | nearest awake %.0f tiles: %s, %s", nearestD, zombieActivity(nearest), H.describe(nearest)) or ""))
    end
end

-- Chapters ----------------------------------------------------------------------------------------

function Story.noteStreet(zombie, reason) Story.street[tostring(zombie)] = reason end
function Story.noteStreetSeen(n) if n > Story.streetMaxSeen then Story.streetMaxSeen = n end end

local LEGIT = { ["chasing"] = true, ["wandering by day (DaytimeWanderers)"] = true }

local function chapterEnd(oldPhase)
    if not oldPhase then return end
    local secs = Story.phaseStartReal and (getTimestampMs() - Story.phaseStartReal) / 1000 or 0
    local stats, statsText, ticks = {}, "none", 0
    if H.Brain then stats, statsText, ticks = H.Brain.takePhaseStats() end
    local reasons, distinct, bad = {}, 0, 0
    for _, reason in pairs(Story.street) do
        distinct = distinct + 1
        reasons[reason] = (reasons[reason] or 0) + 1
        if not LEGIT[reason] and not string.find(reason, "^woken") then bad = bad + 1 end
    end
    local rtext = {}
    for k, v in pairs(reasons) do rtext[#rtext + 1] = k .. " " .. v end
    table.sort(rtext)
    local problems = {}
    if bad > 0 and oldPhase == "day" then
        problems[#problems + 1] = bad .. " zombies awake on the street near a player without being disturbed"
    end
    local function stat(k) return stats[k] or 0 end
    if stat("walk ended: ASLEEP OUTDOORS") > 0 then
        problems[#problems + 1] = stat("walk ended: ASLEEP OUTDOORS") .. " walks ended asleep OUTDOORS"
    end
    if stat("walk leg failed") > 0 then problems[#problems + 1] = stat("walk leg failed") .. " walk legs failed" end
    if stat("no free room yet, asleep where it stands") > 0 then
        problems[#problems + 1] = "zombies found no free room " .. stat("no free room yet, asleep where it stands") .. " times (asleep where they stood)"
    end
    -- the budget doing its job is no problem: only when Brain is short of time often (test 17: 1948 of
    -- about 200 000 ticks, 1 %, was reported as a problem; the slowest tick was 2 ms)
    local over = stat("ticks over the time budget")
    if over > 0 and ticks > 0 and over / ticks > 0.05 then
        problems[#problems + 1] = string.format("%d of %d ticks (%.0f %%) hit the CPU budget (big population?)", over, ticks,
            100 * over / ticks)
    end
    if stat("seconds at the walk rate limit") > 0 then
        problems[#problems + 1] = stat("seconds at the walk rate limit") .. " seconds at the walk rate limit"
    end
    H.info("chapter", string.format("==== END OF %s (%s - %s, %.0f real s, %d brain ticks) ==== street (day): %d distinct awake zombies near a player%s, at most %d in view at once | brain: %s | PROBLEMS: %s",
        string.upper(tostring(oldPhase)), tostring(Story.phaseStartClock), clock(), secs, ticks, distinct,
        #rtext > 0 and (" (" .. table.concat(rtext, ", ") .. ")") or "", Story.streetMaxSeen, statsText,
        #problems > 0 and table.concat(problems, "; ") or "none"))
end

local function chapterStart(phase, source)
    Story.phaseStartReal, Story.phaseStartClock = getTimestampMs(), clock()
    Story.street, Story.streetMaxSeen = {}, 0
    local cell = getCell()
    local n, asleep, indoorsN = 0, 0, 0
    if cell then
        local list = cell:getZombieList()
        n = list:size()
        for i = 0, n - 1 do
            local z = list:get(i)
            if not H.Brain or H.Brain.isManaged(z) then
                if z:isUseless() then asleep = asleep + 1 end
                local sq = z:getCurrentSquare()
                if sq and sq:getBuilding() then indoorsN = indoorsN + 1 end
            else
                n = n - 1
            end
        end
    end
    H.info("chapter", string.format("==== %s BEGINS at %s (%s) ==== zombies loaded %d: asleep %d, indoors %d, outdoors %d",
        string.upper(tostring(phase)), clock(), tostring(source or "?"), n, asleep, indoorsN, n - indoorsN))
end

Bus.on("PhaseChanged", function(phase, old, source)
    if not H.Log.verbose() then return end
    chapterEnd(old)
    chapterStart(phase, source)
end, "Hivelight")

local lastScene = 0
Events.OnTick.Add(function()
    if not H.Log.verbose() or isServer() then return end
    local t0 = getTimestampMs()
    H.try("Story.players", checkPlayers)
    H.Perf.add("log story", t0)
    local now = getTimestampMs()
    if now - lastScene >= Story.SCENE_MS then
        lastScene = now
        H.try("Story.scene", scene)
        H.Perf.add("log story", now)
    end
end)

return Story
