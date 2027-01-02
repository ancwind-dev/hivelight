-- Hivelight core: namespace, version, side detection and logging.
-- Every other Hivelight file starts with  require "Hivelight/Core".
--
-- Logging
--   H.info(cat, ...)   always: the Hivelight log file, and console.txt but for the lines about single
--                      zombies (Log.FILE_ONLY)
--   H.warn(cat, ...)   always: console.txt and the Hivelight log file
--   H.debug(cat, ...)  log file only, when verbose (game started with -debug, or sandbox "Debug log" on)
--   H.trace(cat, ...)  same as debug; for high-volume lines (snapshots, per-step progress)
--
-- The log file is opened when the game starts; earlier lines are kept in memory until then, so the main
-- menu does not create files. Side is sp, client or server.
--   verbose:  Hivelight_<side>_<unix time>.log, a new file every game session (for testing)
--   normal:   Hivelight_<side>.log, rewritten every game session: players do not collect files,
--             and a bug report always points at the same file
-- Where: Build 42.23 gives every mod its own folder, Zomboid/mod_storage/hivelight/ (getModStorage; the
-- game lowercases the id). Before 42.23 getFileWriter wrote to Zomboid/Lua/ (kept as the fallback).

Hivelight = Hivelight or {}
local H = Hivelight

H.MOD_ID = "Hivelight"
H.VERSION = "0.9.5"

-- Sides. In singleplayer isClient() and isServer() are both false and this one Lua state is both sides.
-- MP clients also load media/lua/server, so server files must check H.isAuthority() themselves.
function H.isAuthority() return not isClient() end        -- server or SP: decides the phase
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

local function verboseNow()
    if getDebug() then return true end
    return H.Config ~= nil and H.Config.get("DebugLog") == true
end
-- Asked thousands of times a second (every H.debug): worked out once a tick (OnTick below), and every
-- time until the first tick (main menu, loading).
local verboseCached = nil
function Log.verbose()
    if verboseCached == nil then return verboseNow() end
    return verboseCached
end

-- Written at the top of every log file: how to read it.
H.LOG_LEGEND = {
    "Line: <real seconds since boot> <game time> <LEVEL> [category] text | zombie#id at x,y,z indoors/outdoors useless= state= path= target=",
    "useless=true means asleep. path: where the game's pathfinder sends the zombie. Ids are reused by the game.",
    "[chapter]  a phase began or ended, with what happened during it and the problems found",
    "[scene]    every 10 s: where the player is, what they do, what zombies are around them and what they are doing",
    "[player]   the player changed something: invisible/god/ghost mode, light on/off, game speed, entered or left a building, teleported",
    "[summary]  every 10 s: zombie counts by state and the brain's decisions in the last 10 s",
    "[weather]  heavy rain, snow or fog began to count as night, or cleared (sandbox WeatherAsNight)",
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
    "[menu]     what the tester clicked in the debug panel or menu",
    "[check]    the checklist of the debug panel: what the tester marked as working or wrong",
    "[odd]      a strange case the mod noticed itself, once per case: stuck, outside, double, awake (also in oddities.txt)",
    "[mark]     the tester pressed \"Mark in the log\": something looked strange here and now",
}

-- Not copied to the console: lines about single zombies. One line there takes the game ~2 ms (test 103, a
-- car in Louisville: 14-16 [street] lines in one tick were jerks of 34-37 ms, none was 1 ms).
Log.FILE_ONLY = { street = true, homing = true, nest = true, thump = true, wake = true, net = true }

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

-- append: add to the file (reopening after a flush) instead of starting it anew
local function openWriter(append)
    if type(getModStorage) == "function" then
        local ok, storage = pcall(getModStorage, "Hivelight")
        if ok and storage then
            local okW, w = pcall(function()
                if append then return storage:appender(Log.name) end
                return storage:writer(Log.name)
            end)
            if okW and w then
                Log.dir = "Zomboid/mod_storage/hivelight/"
                return w
            end
        end
    end
    local ok, w = pcall(getFileWriter, Log.name, true, append)
    if ok and w then
        Log.dir = "Zomboid/Lua/"
        return w
    end
    return nil
end

function Log.open()
    if Log.writer or Log.failed then return end
    if Log.verbose() then
        Log.name = "Hivelight_" .. H.side() .. "_" .. tostring(getTimestamp()) .. ".log"
    else
        Log.name = "Hivelight_" .. H.side() .. ".log"
    end
    Log.writer = openWriter(false)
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
    print("[Hivelight] log file: " .. tostring(Log.dir) .. Log.name)
end

-- The writer has no flush; closing and reopening in append mode puts the lines on disk,
-- so a crash loses at most FLUSH_MS of log.
function Log.flush()
    if not Log.writer or not Log.dirty then return end
    Log.writer:close()
    Log.writer = openWriter(true)
    Log.dirty = false
    if not Log.writer then Log.failed = true end
end

function Log.write(level, cat, ...)
    local text = join(...)
    local line = stamp() .. " " .. clock() .. " " .. level .. " [" .. tostring(cat) .. "] " .. text
    writeLine(line)
    if level == "WARN " or (level == "INFO " and not Log.FILE_ONLY[cat]) then
        print("[Hivelight] " .. (level == "WARN " and "WARN " or "") .. "[" .. tostring(cat) .. "] " .. text)
    end
end

function H.info(cat, ...) Log.write("INFO ", cat, ...) end
function H.warn(cat, ...) Log.write("WARN ", cat, ...) end
function H.debug(cat, ...) if Log.verbose() then Log.write("DEBUG", cat, ...) end end
function H.trace(cat, ...) if Log.verbose() then Log.write("TRACE", cat, ...) end end

-- Runs fn in pcall so one broken handler (ours or another mod's) never stops the loop that called it.
-- A handler that fails every tick (a game or mod update changed something it uses) would write the same
-- line 30-60 times a second to the log and console.txt. The first ERR_FULL failures of each place are
-- written, then one line per ERR_EVERY_MS with how many were left out.
H.ERR_FULL, H.ERR_EVERY_MS = 5, 60000
local errs = {}
function H.try(where, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then
        local e = errs[where]
        if not e then
            e = { n = 0, quiet = 0, last = 0 }
            errs[where] = e
        end
        e.n = e.n + 1
        local now = getTimestampMs()
        if e.n <= H.ERR_FULL then
            e.last = now
            H.warn("error", where .. ": " .. tostring(err))
            if e.n == H.ERR_FULL then H.warn("error", where .. ": failed " .. e.n .. " times, from now on one line a minute") end
        elseif now - e.last >= H.ERR_EVERY_MS then
            H.warn("error", where .. ": " .. tostring(err) .. string.format(" (and %d more times in the last %.0f s, %d in all)",
                e.quiet, (now - e.last) / 1000, e.n))
            e.quiet, e.last = 0, now
        else
            e.quiet = e.quiet + 1
        end
    end
    return ok, err
end
-- failures so far, by place (self-tests, debug menu)
function H.errorCounts()
    local out = {}
    for where, e in pairs(errs) do out[where] = e.n end
    return out
end

-- Players this Lua state knows about: local ones in SP / on a client, everyone online on an MP client.
-- Built once a tick (H.hidden asks for it for every zombie it checks); callers only read it. Before the
-- first tick (loading, OnGameStart) it is built at every call: players are still being created.
local tick, playersTick, playersList = 0, -1, {}
function H.players()
    if tick > 0 and playersTick == tick then return playersList end
    local list = isClient() and getOnlinePlayers() or IsoPlayer.getPlayers()
    local out = {}
    if list then
        for i = 0, list:size() - 1 do
            local p = list:get(i)
            if p and not p:isDead() then out[#out + 1] = p end
        end
    end
    playersTick, playersList = tick, out
    return out
end

-- Can a local player see this square now (or could, with a clear line of sight)? Only local players
-- are known here (SP, or this MP client's split-screen players); idea from the QuietDark mod.
function H.seenByLocalPlayer(sq)
    if not sq then return false end
    -- by player number: since 42.23 getPlayers() is a new list without empty slots, its index is not it
    for _, p in ipairs(H.players()) do
        if p:isLocalPlayer() then
            local i = p:getPlayerNum()
            if sq:isSeen(i) or sq:isCouldSee(i) then return true end
        end
    end
    return false
end

-- Out of sight: nobody can see this square, so a zombie may appear or vanish there (see Brain).
-- Far from every player (FAR), or not too close (NEAR) and no local player can see it. Remote players
-- (MP) are never asked what they see: within FAR of one of them it counts as seen.
H.SIGHT = { FAR = 35, NEAR = 12, SCREEN_MAX = 90 }   -- SCREEN_MAX: no screen is wider than this from a player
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

-- On a local player's screen (outdoor squares only: the inside of a building far away is under its roof).
-- Test 47, a car at zoom 2.5: the camera is zoomed out and leads ahead of the car, zombies 35-50 tiles
-- ahead were on screen but "unseen" (beyond FAR): the tester saw them vanish (moved into houses).
H.SCREEN_MARGIN = 96    -- px around the screen; a zombie stands ~2 tiles above its square
local function onScreen(p, sq)
    if not isoToScreenX or not p:isLocalPlayer() or sq:getRoom() then return false end
    local i = p:getPlayerNum()
    local x, y, z = sq:getX() + 0.5, sq:getY() + 0.5, sq:getZ()
    local sx, sy = isoToScreenX(i, x, y, z), isoToScreenY(i, x, y, z)
    if not sx or not sy then return false end
    local core, m = getCore(), H.SCREEN_MARGIN
    return sx >= -m and sx <= core:getScreenWidth() + m and sy >= -m and sy <= core:getScreenHeight() + m * 2
end
H.onScreen = onScreen

function H.hidden(sq)
    if not sq then return false end
    local x, y = sq:getX() + 0.5, sq:getY() + 0.5
    local S = H.SIGHT
    for _, p in ipairs(H.players()) do
        local dx, dy = p:getX() - x, p:getY() - y
        local d2 = dx * dx + dy * dy
        if H.isArriving(p) then
            -- just arrived: the world around them is still loading, it does not count
        elseif d2 < S.NEAR * S.NEAR then
            return false
        elseif d2 < S.SCREEN_MAX * S.SCREEN_MAX and onScreen(p, sq) then
            return false
        elseif d2 < S.FAR * S.FAR then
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
-- The player sleeping in a bed is fast-forward too: the game runs time as fast as at speed 3-4 and the
-- screen is dark (before this a dawn slept through left the dawn walkers on the street at wake-up).
-- It counts only once it has lasted FAST_HOLD_MS (test 50: the tester taps speed 4 for under a second to
-- skip a timed action; on such a tap a woken zombie standing 10 tiles away in plain sight was moved into a
-- basement at once, the tester heard it and then it was gone). The start is noted every tick (OnTick below).

H.FAST_SPEED = 2
H.FAST_HOLD_MS = 2000
local allAsleep = IsoPlayer and IsoPlayer.allPlayersAsleep
local fastSince = nil       -- real ms when the current fast-forward began
local function fastRaw()
    if (getGameSpeed() or 1) >= H.FAST_SPEED then return true end
    return allAsleep ~= nil and allAsleep() == true
end
function H.fastForward()
    if isClient() or isServer() then return false end
    return fastSince ~= nil and getTimestampMs() - fastSince >= H.FAST_HOLD_MS and fastRaw()
end

-- May a zombie be moved here instantly: nobody sees the square, or time is fast-forwarded.
function H.unwatched(sq)
    return sq ~= nil and (H.fastForward() or H.hidden(sq))
end
-- the same, as text for logs
function H.unwatchedWhy(sq)
    if not H.hidden(sq) then
        return (getGameSpeed() or 1) < H.FAST_SPEED and "fast-forward (player asleep)" or "fast-forward"
    end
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

-- An upper floor with nothing above it on any level: a roof, a balcony, a floor whose roof is gone. The map
-- draws rooms there too (test 101: the porch roof of a bar near Louisville is the room 'bar' of level 1,
-- the author saw eight sleepers standing on it). The ground floor is not asked: a ruin has walls at least.
function H.openSky(sq)
    if not sq then return false end
    local z = sq:getZ()
    if z <= 0 then return false end
    local chunk, cell = sq:getChunk(), getCell()
    if not chunk or not cell then return false end
    for level = z + 1, chunk:getMaxLevel() do
        local up = cell:getGridSquare(sq:getX(), sq:getY(), level)
        if up and up:getObjects():size() > 0 then return false end
    end
    return true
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

-- The same for lines written only with the debug log on: H.debug drops the line, but its text was still
-- put together (a dozen calls into the game for every zombie moved).
function H.describeDebug(zombie)
    return Log.verbose() and H.describe(zombie) or ""
end

-- Perf: real time each part of Hivelight takes, for the summary line (test 14: the author saw the FPS
-- drop and we could not tell how much of it was us). Millisecond clock: a single call reads 0 or 1 ms,
-- but the sum over thousands of calls is right on average.
local Perf = { parts = {}, inside = {}, ticks = 0, since = getTimestampMs(), spent = 0 }   -- spent: ms since the start, all parts
H.Perf = Perf
function Perf.add(name, t0)
    local dt = getTimestampMs() - t0
    local p = Perf.parts[name]
    if not p then
        p = { sum = 0, max = 0, calls = 0 }
        Perf.parts[name] = p
    end
    p.sum, p.calls = p.sum + dt, p.calls + 1
    Perf.spent = Perf.spent + dt
    if dt > p.max then p.max = dt end
end
-- a share of a part counted already (what Brain's time goes to): shown, not added to the total
function Perf.addInside(name, t0)
    local p = Perf.inside[name]
    if not p then
        p = { sum = 0, calls = 0 }
        Perf.inside[name] = p
    end
    p.sum, p.calls = p.sum + getTimestampMs() - t0, p.calls + 1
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
    -- PZ_Optimization may call the counter below 60 times a second and Brain on every frame (test 84: "4.5 ms
    -- a tick" was 0.3 ms): the larger number is the real one
    local brain = Perf.parts["brain"]
    local ticks = math.max(1, math.max(Perf.ticks, brain and brain.calls or 0))
    local total, parts = 0, {}
    for name, p in pairs(Perf.parts) do
        total = total + p.sum
        parts[#parts + 1] = string.format("%s %.2f (max %d)", name, p.sum / ticks, p.max)
    end
    table.sort(parts)
    -- switched off: the numbers to compare with (round 108, the same street driven with and without)
    local off = H.Config and H.Config.get("Enabled") ~= true
    local text = string.format("%.0f ticks/s, Hivelight%s %.2f ms/tick, %.1f %% of the time: ", ticks / secs,
        off and " SWITCHED OFF" or "", total / ticks, total / secs / 10)
        .. (#parts > 0 and table.concat(parts, ", ") or "nothing")
    local inside = {}
    for name, p in pairs(Perf.inside) do
        inside[#inside + 1] = string.format("%s %d ms in %d", name, p.sum, p.calls)
    end
    table.sort(inside)
    if #inside > 0 then text = text .. " | of brain: " .. table.concat(inside, ", ") end
    Perf.parts, Perf.inside, Perf.ticks, Perf.since = {}, {}, 0, now
    Perf.last, Perf.lastMs, Perf.lastShare = text, total / ticks, total / secs / 10
    return text
end

Events.OnGameStart.Add(Log.open)
Events.OnServerStarted.Add(Log.open)
Events.OnTick.Add(function()
    local now = getTimestampMs()
    tick = tick + 1             -- H.players() is built again
    verboseCached = verboseNow()
    if not isClient() and not isServer() then
        if fastRaw() then
            if not fastSince then fastSince = now end
        elseif fastSince then
            local held = now - fastSince
            fastSince = nil
            if verboseCached then
                Log.write("DEBUG", "player", string.format("fast-forward ended after %.1f s%s", held / 1000,
                    held < H.FAST_HOLD_MS and " (too short: moves stayed as at normal speed)" or ""))
            end
        end
    end
    Perf.ticks = Perf.ticks + 1
    if now - Log.lastFlush >= Log.FLUSH_MS then
        Log.lastFlush = now
        Log.flush()
        Perf.add("log flush", now)
    end
end)
