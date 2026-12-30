-- Compatibility: Aftermath (Workshop 3861471562, mod id RiotAftermath, files of 1.37.0 read 2026-12-30).
-- It dresses the towns as after riots: wrecks, road blocks, trash, taped and boarded houses, burnt rooms.
-- It makes a few zombies at its scenes (addZombiesOnSquare) and never touches one again: to us they are
-- newcomers like any other. It shares no function or data with Hivelight. What matters to us:
--   * its tape between posts and on doors does not block (tile properties), planks are the game's own
--     IsoBarricade (sandbox BreakIn), smashed windows are open ways in;
--   * it works when chunks load, as we do: RiotAftermath.runQueue, up to about 3-6 ms a frame, while our
--     Brain may take up to 12 ms in a burst. Both in one frame could be a jerk while driving in a town;
--   * the camp beds of its school shelters go on squares that are free for the game (isFree(false)), which
--     does not look at zombies: a bed may be put on a sleeper.
-- So far this module only measures (verbose log only), to see whether anything has to change:
--   [perf] Aftermath: its time and ours in the same frames, the longest frames and whose time was in them
--   [compat] Aftermath: sleepers standing in one of its solid things
-- The street work runs in single player and on the server, so a client of a server measures nothing.

require "Hivelight/Compat"
local H = Hivelight

local Aftermath = {
    REPORT_MS = 10000,
    JERK_MS = 50,           -- a frame this long is counted as a jerk ...
    PAUSE_MS = 3000,        -- ... longer than this it was a pause or a loading screen
    LOOKS_PER_TICK = 40,    -- zombies looked at per tick for the check of the sleepers
}
H.Compat.Aftermath = Aftermath

local street = 0            -- ms of its street work since our last tick
local function fresh()
    return { ticks = 0, theirs = 0, theirsMax = 0, theirTicks = 0, ours = 0, both = 0, bothMax = 0,
        frameMax = 0, frameText = "", jerks = 0, jerksTheirs = 0, jerksOurs = 0 }
end
local sum = fresh()
local lastTick, lastSpent, lastReport = nil, 0, 0

-- One frame: gap ms since our last tick, of them theirs (its street work) and ours (all of Hivelight).
function Aftermath.note(gap, theirs, ours)
    if gap > Aftermath.PAUSE_MS then return end
    sum.ticks = sum.ticks + 1
    sum.theirs, sum.ours = sum.theirs + theirs, sum.ours + ours
    if theirs > 0 then sum.theirTicks = sum.theirTicks + 1 end
    if theirs > sum.theirsMax then sum.theirsMax = theirs end
    if theirs > 0 and ours > 0 then sum.both = sum.both + 1 end
    if theirs + ours > sum.bothMax then sum.bothMax = theirs + ours end
    if gap > sum.frameMax then
        sum.frameMax = gap
        sum.frameText = string.format("Aftermath %d, Hivelight %d", theirs, ours)
    end
    if gap >= Aftermath.JERK_MS then
        sum.jerks = sum.jerks + 1
        -- a third of the frame or more was theirs / ours
        if theirs * 3 >= gap then sum.jerksTheirs = sum.jerksTheirs + 1 end
        if ours * 3 >= gap then sum.jerksOurs = sum.jerksOurs + 1 end
    end
end

function Aftermath.text()
    local s = sum
    sum = fresh()
    if s.ticks == 0 then return nil end
    local st = RiotAftermath and RiotAftermath.stats or {}
    return string.format("Aftermath street work %.2f ms/tick (max %d, in %d of %d ticks), Hivelight %.2f; both in one tick %d times, together max %d ms"
        .. " | longest frame %d ms (%s) | frames of %d+ ms: %d, a third or more Aftermath %d, Hivelight %d"
        .. " | its chunks %s, scenes %s, zombies %s",
        s.theirs / s.ticks, s.theirsMax, s.theirTicks, s.ticks, s.ours / s.ticks, s.both, s.bothMax,
        s.frameMax, s.frameText, Aftermath.JERK_MS, s.jerks, s.jerksTheirs, s.jerksOurs,
        tostring(st.chunks), tostring(st.scenes), tostring(RiotAftermath and RiotAftermath.zombieCount or 0))
end

-- The solid thing of Aftermath on this square, or nil.
local function solidThing(sq)
    if sq:isFree(false) then return nil end
    local objects = sq:getObjects()
    for i = 1, objects:size() - 1 do
        local sprite = objects:get(i):getSprite()
        local name = sprite and sprite:getName()
        if name and string.sub(name, 1, 14) == "riot_aftermath" then return name end
    end
    return nil
end

local cursor, inside, examples = nil, 0, {}
local reported = -1
local function lookAtSleepers()
    if not cursor then return end
    local list = getCell():getZombieList()
    local last = math.min(cursor + Aftermath.LOOKS_PER_TICK, list:size()) - 1
    for i = cursor, last do
        local z = list:get(i)
        local sq = z:isUseless() and z:getCurrentSquare()
        local thing = sq and solidThing(sq)
        if thing then
            inside = inside + 1
            if #examples < 5 then
                examples[#examples + 1] = string.format("%d,%d,%d %s", sq:getX(), sq:getY(), sq:getZ(), thing)
            end
        end
    end
    cursor = last + 1
    if cursor < list:size() then return end
    cursor = nil
    if inside ~= reported then
        reported = inside
        H.debug("compat", "Aftermath: sleepers standing in one of its solid things: " .. inside
            .. (inside > 0 and (" (" .. table.concat(examples, "; ") .. ")") or ""))
    end
end

local function onTick()
    local now, spent = getTimestampMs(), H.Perf.spent
    local theirs, ours = street, spent - lastSpent
    street, lastSpent = 0, spent
    local gap = lastTick and now - lastTick
    lastTick = now
    if not gap or not H.Log.verbose() then return end
    Aftermath.note(gap, theirs, ours)
    lookAtSleepers()
    if now - lastReport >= Aftermath.REPORT_MS then
        lastReport = now
        local text = Aftermath.text()
        if text then H.debug("perf", text) end
        if not cursor then cursor, inside, examples = 0, 0, {} end
    end
end

-- Its street work, timed. Its files in lua/server are loaded with the world, after Compat.start.
local function wrap()
    local RA = RiotAftermath
    if type(RA) ~= "table" or type(RA.runQueue) ~= "function" then return false end
    if RA.HivelightTimed then return true end
    local runQueue = RA.runQueue
    RA.runQueue = function(...)
        local t0 = getTimestampMs()
        local done = runQueue(...)
        street = street + getTimestampMs() - t0
        return done
    end
    RA.HivelightTimed = true
    return true
end
Aftermath.wrap = wrap

local OPTIONS = { "KeepRoadsOpen", "OuterStreets", "ExploredAreas", "StartDay", "Trash", "Interiors", "Wrecks", "Scenes",
    "SceneZombies", "TapedHouses", "BurntBuildings", "SmashedWindows", "Shelters" }

local function start()
    if isClient() then return end
    if not wrap() then
        H.info("compat", "Aftermath has changed (no runQueue): its street work is not timed")
        return
    end
    local parts = {}
    for _, name in ipairs(OPTIONS) do
        local ok, v = pcall(RiotAftermath.opt, name)
        parts[#parts + 1] = name .. "=" .. (ok and tostring(v) or "?")
    end
    H.info("compat", "Aftermath, inner version " .. tostring(RiotAftermath.VERSION) .. ": " .. table.concat(parts, " "))
    Events.OnTick.Add(function() H.try("compat Aftermath", onTick) end)
end

H.Compat.define({
    id = "Aftermath",
    mods = { "RiotAftermath" },
    init = function()
        local function begin() H.try("compat Aftermath start", start) end
        Events.OnGameStart.Add(begin)
        Events.OnServerStarted.Add(begin)
    end,
})

return Aftermath
