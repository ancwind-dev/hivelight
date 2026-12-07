-- Hivelight core: namespace, version, side detection and logging.
-- Every other Hivelight file starts with  require "Hivelight/Core".
--
-- Logging
--   H.info(cat, ...)   always: console.txt and the Hivelight log file
--   H.warn(cat, ...)   always: console.txt and the Hivelight log file
--   H.debug(cat, ...)  log file only, when verbose (game started with -debug, or sandbox "Debug log" on)
--   H.trace(cat, ...)  same as debug; for high-volume lines (snapshots, per-step progress)
--
-- The log file is opened when the game starts; earlier lines are kept in memory until then, so the main
-- menu does not create files. Side is sp, client or server.
--   verbose:  Zomboid/Lua/Hivelight_<side>_<unix time>.log, a new file every game session (for testing)
--   normal:   Zomboid/Lua/Hivelight_<side>.log, rewritten every game session: players do not collect files,
--             and a bug report always points at the same file

Hivelight = Hivelight or {}
local H = Hivelight

H.MOD_ID = "Hivelight"
H.VERSION = "0.7.0"

-- Sides. In singleplayer isClient() and isServer() are both false and this one Lua state is both sides.
-- MP clients also load media/lua/server, so server files must check H.isAuthority() themselves.
function H.isAuthority() return not isClient() end        -- server or SP: decides the phase
function H.hasLocalPlayer() return not isServer() end     -- client or SP: has a screen and a player
function H.isMultiplayer() return isClient() or isServer() end

function H.side()
    if isServer() then return "server" end
    if isClient() then return "client" end
    return "sp"
end

-- Log ----------------------------------------------------------------------------------------------

local Log = {
    started = getTimestampMs(),
    pending = {},       -- lines written before the file is opened
    writer = nil,
    name = nil,
    failed = false,
    dirty = false,
    lastFlush = 0,
    FLUSH_MS = 2000,
}
H.Log = Log

function Log.verbose()
    if getDebug() then return true end
    return H.Config ~= nil and H.Config.get("DebugLog") == true
end

-- Written at the top of every log file: how to read it.
H.LOG_LEGEND = {
    "Line: <real seconds since boot> <game time> <LEVEL> [category] text | zombie#id at x,y,z indoors/outdoors useless= state= path= target=",
    "useless=true means asleep. path: where the game's pathfinder sends the zombie. Ids are reused by the game.",
    "[chapter]  a phase began or ended, with what happened during it and the problems found",
    "[scene]    every 10 s: where the player is, what they do, what zombies are around them and what they are doing",
    "[player]   the player changed something: invisible/god/ghost mode, light on/off, game speed, entered or left a building, teleported",
    "[summary]  every 10 s: zombie counts by state and the brain's decisions in the last 10 s",
    "[street]   PROBLEM CANDIDATE: an awake zombie on the street near a player in daytime (once per zombie, with the reason)",
    "[place]    a zombie moved instantly where no player could see it, or while time is fast-forwarded (into a nest by day, out to the street by night)",
    "[stack]    every 10 s if any: zombies sharing a tile with another, with examples",
    "[homing]   a zombie walking (to a nest by day, out of a building by night), leg by leg",
    "[story]    the whole walk of one zombie in one line, written when the walk ends",
    "[wake]     a sleeping zombie woke up: noise, attacked, a player close by, a nest-mate woke it",
    "[nest]     choosing a building, entrances, exits",
    "[hibernate] by day a zombie with no loaded room near left the world (sandbox Hibernate); at dusk it came back on its spot",
    "[arrival]  a player arrived somewhere (teleport, spawn chooser): zombies around may be moved in their sight for a while",
    "[compat]   integrations with other mods: enabled, and what they reported",
    "[menu]     what the tester clicked in the debug menu",
}

local function join(...)
    local parts = {}
    for i = 1, select("#", ...) do
        parts[#parts + 1] = tostring((select(i, ...)))
    end
    return table.concat(parts, " ")
end

local function clock()
    local gt = getGameTime()
    if not gt then return "--:--" end
    return string.format("%02d:%02d", gt:getHour(), gt:getMinutes())
end

local function stamp()
    return string.format("%9.3f", (getTimestampMs() - Log.started) / 1000)
end

local function writeLine(line)
    if Log.writer then
        Log.writer:writeln(line)
        Log.dirty = true
    elseif not Log.failed then
        if #Log.pending < 2000 then Log.pending[#Log.pending + 1] = line end
    end
end

function Log.open()
    if Log.writer or Log.failed then return end
    if Log.verbose() then
        Log.name = "Hivelight_" .. H.side() .. "_" .. tostring(getTimestamp()) .. ".log"
    else
        Log.name = "Hivelight_" .. H.side() .. ".log"
    end
    Log.writer = getFileWriter(Log.name, true, false)
    if not Log.writer then
        Log.failed = true
        print("[Hivelight] WARN could not open log file " .. Log.name)
        return
    end
    Log.writer:writeln("Hivelight " .. H.VERSION .. " log, side " .. H.side() .. ", verbose " .. tostring(Log.verbose()))
    for _, line in ipairs(H.LOG_LEGEND) do Log.writer:writeln("# " .. line) end
    for _, line in ipairs(Log.pending) do Log.writer:writeln(line) end
    Log.pending = {}
    Log.dirty = true
    print("[Hivelight] log file: Zomboid/Lua/" .. Log.name)
end

-- The writer has no flush; closing and reopening in append mode puts the lines on disk,
-- so a crash loses at most FLUSH_MS of log.
function Log.flush()
    if not Log.writer or not Log.dirty then return end
    Log.writer:close()
    Log.writer = getFileWriter(Log.name, true, true)
    Log.dirty = false
    if not Log.writer then Log.failed = true end
end

function Log.write(level, cat, ...)
    local text = join(...)
    local line = stamp() .. " " .. clock() .. " " .. level .. " [" .. tostring(cat) .. "] " .. text
    writeLine(line)
    if level == "INFO " or level == "WARN " then
        print("[Hivelight] " .. (level == "WARN " and "WARN " or "") .. "[" .. tostring(cat) .. "] " .. text)
    end
end

function H.info(cat, ...) Log.write("INFO ", cat, ...) end
function H.warn(cat, ...) Log.write("WARN ", cat, ...) end
function H.debug(cat, ...) if Log.verbose() then Log.write("DEBUG", cat, ...) end end
function H.trace(cat, ...) if Log.verbose() then Log.write("TRACE", cat, ...) end end

-- Runs fn in pcall so one broken handler (ours or another mod's) never stops the loop that called it.
function H.try(where, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then H.warn("error", where .. ": " .. tostring(err)) end
    return ok, err
end

-- Players this Lua state knows about: local ones in SP / on a client, everyone online on an MP client.
function H.players()
    local list = isClient() and getOnlinePlayers() or IsoPlayer.getPlayers()
    local out = {}
    if not list then return out end
    for i = 0, list:size() - 1 do
        local p = list:get(i)
        if p and not p:isDead() then out[#out + 1] = p end
    end
    return out
end

-- Can a local player see this square now (or could, with a clear line of sight)? Only local players
-- are known here (SP, or this MP client's split-screen players); idea from the QuietDark mod.
function H.seenByLocalPlayer(sq)
    if not sq then return false end
    local list = IsoPlayer.getPlayers()
    if not list then return false end
    for i = 0, list:size() - 1 do
        if list:get(i) and (sq:isSeen(i) or sq:isCouldSee(i)) then return true end
    end
    return false
end

-- Out of sight: nobody can see this square, so a zombie may appear or vanish there (see Brain).
-- Far from every player (FAR), or not too close (NEAR) and no local player can see it. Remote players
-- (MP) are never asked what they see: within FAR of one of them it counts as seen.
H.SIGHT = { FAR = 35, NEAR = 12 }
-- Players who just arrived somewhere (teleport, a spawn chooser, a long-distance move): while their
-- world is still loading in, what they "see" does not count (H.arrive). player -> until (ms).
H.arriving = setmetatable({}, { __mode = "k" })
H.ARRIVAL_MS = 20000

-- why: text for the log. ms: how long (default H.ARRIVAL_MS).
function H.arrive(player, why, ms)
    if not player then return end
    local untilMs = getTimestampMs() + (ms or H.ARRIVAL_MS)
    if (H.arriving[player] or 0) >= untilMs then
        -- already arriving for longer (test 22: Spawn Selector said 30 s, our teleport check then 20 s)
        H.debug("arrival", tostring(player:getUsername()) .. " arrival again (" .. tostring(why) .. "): the longer window stays")
        return
    end
    H.arriving[player] = untilMs
    H.info("arrival", tostring(player:getUsername()) .. string.format(" arrived at %.0f,%.0f,%d (%s): for %.0f s zombies around may be moved in their sight",
        player:getX(), player:getY(), math.floor(player:getZ()), tostring(why), (ms or H.ARRIVAL_MS) / 1000))
end

function H.isArriving(player)
    local t = H.arriving[player]
    if not t then return false end
    if getTimestampMs() < t then return true end
    H.arriving[player] = nil
    return false
end

function H.hidden(sq)
    if not sq then return false end
    local x, y = sq:getX() + 0.5, sq:getY() + 0.5
    for _, p in ipairs(H.players()) do
        local d = math.sqrt((p:getX() - x) ^ 2 + (p:getY() - y) ^ 2)
        if H.isArriving(p) then
            -- just arrived: the world around them is still loading, it does not count
        elseif d < H.SIGHT.NEAR then
            return false
        elseif d < H.SIGHT.FAR then
            if not p:isLocalPlayer() then return false end
            local i = p:getPlayerNum()
            if sq:isSeen(i) or sq:isCouldSee(i) then return false end
        end
    end
    return true
end

-- Time is fast-forwarded (SP only; game speed 2 = x5 ... 4 = x40). Test 15: at speed 4 a game hour took
-- 4 real s, so a zombie walking home in view for a real minute walked for 15 game hours; dawn walkers were
-- still on the street at noon, dusk walkers broke windows all evening. While time is skipped every move
-- is instant, seen or not (H.unwatched).
H.FAST_SPEED = 2
function H.fastForward()
    if isClient() or isServer() then return false end
    return (getGameSpeed() or 1) >= H.FAST_SPEED
end

-- May a zombie be moved here instantly: nobody sees the square, or time is fast-forwarded.
function H.unwatched(sq)
    return sq ~= nil and (H.fastForward() or H.hidden(sq))
end
-- the same, as text for logs
function H.unwatchedWhy(sq)
    if not H.hidden(sq) then return "fast-forward" end
    for _, p in ipairs(H.players()) do
        if H.arriving[p] and H.isArriving(p) then return "unseen (player arriving)" end
    end
    return "unseen"
end

-- No object blocks it and no character stands on it. isFree(false) ignores zombies (test 15: 318 tiles got
-- two or more zombies placed on them, the author saw them standing and sitting on one tile).
function H.emptySquare(sq, except)
    if not sq or not sq:isFree(false) then return false end
    local list = sq:getMovingObjects()
    local n = list and list:size() or 0
    if n == 0 then return true end
    return n == 1 and except ~= nil and list:get(0) == except
end

-- Distance to the nearest player (math.huge if none).
function H.nearestPlayerDist(x, y)
    local best = math.huge
    for _, p in ipairs(H.players()) do
        local d = math.sqrt((p:getX() - x) ^ 2 + (p:getY() - y) ^ 2)
        if d < best then best = d end
    end
    return best
end

-- Zombie name for logs. In SP every zombie has online id -1, so the object id is used there.
function H.zid(zombie)
    if not zombie then return "zombie#nil" end
    if H.isMultiplayer() then return "zombie#" .. tostring(zombie:getOnlineID()) end
    return "zombie#" .. tostring(zombie:getID())
end

-- Short description of a zombie for logs: id, position, flags, AI state, pathfinding goal.
function H.describe(zombie)
    if not zombie then return "zombie=nil" end
    local target = zombie:getTarget()
    local targetText = "none"
    if target then
        targetText = instanceof(target, "IsoPlayer") and ("player " .. tostring(target:getUsername())) or tostring(target)
    end
    local sq = zombie:getCurrentSquare()
    local path = "none"
    local pfb = zombie:getPathFindBehavior2()
    if pfb and pfb:isGoalLocation() then
        path = string.format("to %.0f,%.0f,%.0f len %.1f", pfb:getTargetX(), pfb:getTargetY(), pfb:getTargetZ(), pfb:getPathLength())
    elseif pfb and pfb:isGoalSound() then
        path = "sound"
    elseif pfb and pfb:isGoalCharacter() then
        path = "character"
    end
    return H.zid(zombie)
        .. string.format(" at %.1f,%.1f,%d", zombie:getX(), zombie:getY(), math.floor(zombie:getZ()))
        .. (sq and sq:getBuilding() and " indoors" or " outdoors")
        .. " useless=" .. tostring(zombie:isUseless())
        .. (zombie:isDead() and " DEAD" or "")
        .. " state=" .. tostring(zombie:getCurrentStateName())
        .. " path=" .. path
        .. " target=" .. targetText
        .. (H.isMultiplayer() and (" remote=" .. tostring(zombie:isRemoteZombie())) or "")
end

-- Perf: real time each part of Hivelight takes, for the summary line (test 14: the author saw the FPS
-- drop and we could not tell how much of it was us). Millisecond clock: a single call reads 0 or 1 ms,
-- but the sum over thousands of calls is right on average.
local Perf = { parts = {}, ticks = 0, since = getTimestampMs() }
H.Perf = Perf
function Perf.add(name, t0)
    local dt = getTimestampMs() - t0
    local p = Perf.parts[name]
    if not p then
        p = { sum = 0, max = 0 }
        Perf.parts[name] = p
    end
    p.sum = p.sum + dt
    if dt > p.max then p.max = dt end
end
-- wrap fn so its time is counted under name (errors still go through H.try)
function Perf.wrap(name, fn)
    return function(...)
        local t0 = getTimestampMs()
        H.try(name, fn, ...)
        Perf.add(name, t0)
    end
end
function Perf.take()
    local now = getTimestampMs()
    local secs = math.max(0.001, (now - Perf.since) / 1000)
    local ticks = math.max(1, Perf.ticks)
    local total, parts = 0, {}
    for name, p in pairs(Perf.parts) do
        total = total + p.sum
        parts[#parts + 1] = string.format("%s %.2f (max %d)", name, p.sum / ticks, p.max)
    end
    table.sort(parts)
    local text = string.format("%.0f ticks/s, Hivelight %.2f ms/tick: ", Perf.ticks / secs, total / ticks)
        .. (#parts > 0 and table.concat(parts, ", ") or "nothing")
    Perf.parts, Perf.ticks, Perf.since = {}, 0, now
    Perf.last, Perf.lastMs = text, total / ticks
    return text
end

Events.OnGameStart.Add(Log.open)
Events.OnServerStarted.Add(Log.open)
Events.OnTick.Add(function()
    local now = getTimestampMs()
    Perf.ticks = Perf.ticks + 1
    if now - Log.lastFlush >= Log.FLUSH_MS then
        Log.lastFlush = now
        Log.flush()
        Perf.add("log flush", now)
    end
end)
