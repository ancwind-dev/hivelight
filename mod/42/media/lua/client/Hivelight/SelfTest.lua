-- Self-test: runs the step 0 checks on the zombies around the player and writes PASS / FAIL lines
-- (category "test") to the log, so a test session does not depend on describing what was seen.
--
--   sleep  zombies are put to sleep; after 10 s each must still be useless and have moved < 1 tile
--   wake   zombies are woken; after 10 s each must no longer be useless
--   nest   zombies walk to the nearest open building; within 135 s each must be asleep inside it
--          (or at the wall of the nearest building if no building around has an open way in)
--   all    sleep, then wake, then nest, on the same zombies
--   api    the public API v2 on the nearest zombie: sleepZombie / wakeZombie / getZombieState and the
--          reason given to onZombieWake, a nest filter refusing every building, a nest provider, a place
--          filter refusing every square (temporary handlers, removed at the end)
--   reserve the nearest zombie gets a knife in the back, a test key it drops at death and blood on the
--          head, leaves the world through a reserve record and comes back at once on its spot (as at
--          dusk); 2 s later the zombie that came back must be the same (Snapshot.diff, every field)
--   phases the automation itself (Brain): force DAWN, within 150 s each zombie must be asleep (in a
--          building, at a wall, or sitting where it sat; asleep in the open after giving up = FAIL); then force DUSK, within 135 s each must be awake and released to
--          roam (outdoors); then the phase follows the clock again
--
-- The automation is paused during sleep / wake / nest (otherwise during the day Brain would send the
-- woken zombies straight back to bed) and runs during "phases". Its previous state comes back at the end.

require "Hivelight/Core"
require "Hivelight/Zombies"
require "Hivelight/Nests"
require "Hivelight/Watch"
require "Hivelight/Brain"
require "Hivelight/Phase"
require "Hivelight/Net"
require "Hivelight/API"
local H = Hivelight
local Zombies, Nests, Watch, Brain, Phase = H.Zombies, H.Nests, H.Watch, H.Brain, H.Phase

local Test = {
    running = false,
    queue = {},
    results = {},
    RADIUS = 25,
    MAX = 8,
    NEST_TIMEOUT_MS = 300000,   -- walks have no fixed limit now (Zombies.NO_PROGRESS_MS); long walks and doors take minutes
    DAWN_TIMEOUT_MS = 300000,   -- the same, plus the Brain rate limit
    DUSK_TIMEOUT_MS = 135000,
    kinds = {},                 -- step -> { kind -> count }, for the summary
    wasPaused = false,
    forcedPhase = false,
    kind = nil, startedAt = 0,  -- the test running now
    outcomes = {},              -- kind -> { ok, text }: how it ended last time this session (debug panel)
}
H.SelfTest = Test

local function after(ms, fn) Test.queue[#Test.queue + 1] = { t = getTimestampMs() + ms, fn = fn } end

local function say(text)
    local player = getPlayer()
    if player then player:setHaloNote(text) end
end

local function dist(x1, y1, x2, y2) return math.sqrt((x1 - x2) ^ 2 + (y1 - y2) ^ 2) end

local function pick()
    local player, cell = getPlayer(), getCell()
    local found = {}
    local list = cell:getZombieList()
    for i = 0, list:size() - 1 do
        local z = list:get(i)
        if not z:isDead() and H.Brain.isManaged(z) then
            local d = dist(z:getX(), z:getY(), player:getX(), player:getY())
            if d <= Test.RADIUS then found[#found + 1] = { z = z, d = d } end
        end
    end
    table.sort(found, function(a, b) return a.d < b.d end)
    local out = {}
    for i = 1, math.min(Test.MAX, #found) do out[i] = found[i].z end
    return out
end

local function record(step, ok)
    local r = Test.results[step] or { pass = 0, total = 0 }
    r.total = r.total + 1
    if ok then r.pass = r.pass + 1 end
    Test.results[step] = r
end

local function alive(z) return z and not z:isDead() and z:getCurrentSquare() ~= nil end

local function countKind(step, kind)
    local k = Test.kinds[step] or {}
    k[kind] = (k[kind] or 0) + 1
    Test.kinds[step] = k
end

local function indoors(z)
    local sq = z:getCurrentSquare()
    return sq ~= nil and sq:getBuilding() ~= nil
end

-- Same as the debug menu: SP changes the phase here, MP asks the server (admin only).
local function forcePhase(phase)
    H.info("test", "force phase " .. phase)
    Test.forcedPhase = phase ~= "clock"
    if isClient() then
        sendClientCommand(getPlayer(), H.Net.MODULE, H.Net.FORCE, { phase = phase })
    else
        H.API.forcePhase("self-test", phase ~= "clock" and phase or nil)
    end
end

local steps = {}

steps.sleep = function(zs, done)
    local recs = {}
    for _, z in ipairs(zs) do
        if alive(z) then
            recs[#recs + 1] = { z = z, x = z:getX(), y = z:getY() }
            H.info("test", "sleep: command for " .. H.describe(z) .. " -> " .. Zombies.command(z, "sleep", "self-test"))
        end
    end
    after(1000, function()
        for _, r in ipairs(recs) do
            if alive(r.z) then H.info("test", "sleep +1s: useless=" .. tostring(r.z:isUseless()) .. " | " .. H.describe(r.z)) end
        end
    end)
    after(10000, function()
        for _, r in ipairs(recs) do
            local z = r.z
            if not alive(z) then
                H.info("test", "SKIP  sleep " .. H.zid(z) .. ": dead or unloaded")
            else
                local moved = dist(r.x, r.y, z:getX(), z:getY())
                local ok = z:isUseless() and moved < 1.0
                local why = ok and "" or ((not z:isUseless()) and " (flag was cleared)" or " (moved while asleep)")
                H.info("test", (ok and "PASS" or "FAIL") .. "  sleep" .. why .. string.format(": moved %.2f in 10 s | ", moved) .. H.describe(z))
                record("sleep", ok)
            end
        end
        done()
    end)
end

steps.wake = function(zs, done)
    local recs = {}
    for _, z in ipairs(zs) do
        if alive(z) then
            recs[#recs + 1] = { z = z, x = z:getX(), y = z:getY() }
            H.info("test", "wake: command for " .. H.describe(z) .. " -> " .. Zombies.command(z, "wake", "self-test"))
        end
    end
    after(10000, function()
        for _, r in ipairs(recs) do
            local z = r.z
            if not alive(z) then
                H.info("test", "SKIP  wake " .. H.zid(z) .. ": dead or unloaded")
            else
                local moved = dist(r.x, r.y, z:getX(), z:getY())
                local ok = not z:isUseless()
                H.info("test", (ok and "PASS" or "FAIL") .. "  wake" .. (ok and "" or " (still useless)")
                    .. string.format(": moved %.2f in 10 s (moving is optional) | ", moved) .. H.describe(z))
                record("wake", ok)
            end
        end
        done()
    end)
end

-- PASS: asleep inside a building ("arrived: nest" / "arrived: already inside"), or asleep at the wall
-- of the nearest building when no building around was open ("arrived: wall"). FAIL: gave up / timeout.
steps.nest = function(zs, done)
    local recs = {}
    for _, z in ipairs(zs) do
        if alive(z) then
            recs[#recs + 1] = { z = z, x = z:getX(), y = z:getY() }
            H.info("test", "nest: command for " .. H.describe(z) .. " -> " .. Zombies.command(z, "nest", "self-test"))
        end
    end
    if #recs == 0 then done() return end

    local started = getTimestampMs()
    local function check()
        local pending = 0
        for _, r in ipairs(recs) do
            if not r.result then
                local z = r.z
                if not alive(z) then
                    r.result = "skip"
                    H.info("test", "SKIP  nest " .. H.zid(z) .. ": dead or unloaded")
                else
                    local d = Zombies.data(z)
                    local secs = (getTimestampMs() - started) / 1000
                    if z:isUseless() and d.state == "sleep" then
                        local reason = tostring(d.sleepReason)
                        local sq = z:getCurrentSquare()
                        local inside = sq and sq:getBuilding() ~= nil
                        local kind
                        if reason == "arrived: breakin" and inside then kind = "broke in"
                        elseif string.find(reason, "^arrived") and inside then kind = "inside"
                        -- it went out of the player's sight on the way: the mod finishes such a walk at once
                        elseif string.find(reason, "^placed in a nest") and inside then kind = "inside, unseen"
                        elseif reason == "arrived: wall" then kind = "wall"
                        else kind = "failed" end
                        r.result = kind
                        countKind("nest", kind)
                        local ok = kind ~= "failed"
                        H.info("test", (ok and "PASS" or "FAIL") .. "  nest (" .. kind .. ", reason: " .. reason .. ")"
                            .. string.format(" after %.0f s, walked %.1f tiles | ", secs, dist(r.x, r.y, z:getX(), z:getY())) .. H.describe(z))
                        record("nest", ok)
                    else
                        pending = pending + 1
                        H.info("test", string.format("nest progress %s after %.0f s | ", H.zid(z), secs) .. H.describe(z))
                    end
                end
            end
        end
        if pending == 0 then done() return end
        if getTimestampMs() - started > Test.NEST_TIMEOUT_MS then
            for _, r in ipairs(recs) do
                if not r.result then
                    r.result = "fail"
                    H.info("test", "FAIL  nest (did not fall asleep in time) | " .. H.describe(r.z))
                    record("nest", false)
                end
            end
            done()
            return
        end
        after(5000, check)
    end
    after(5000, check)
end

-- Generic "wait until every zombie is done" loop for the phase steps.
-- judge(z, secs) returns nil while the zombie is still on its way, or ok, kind, text when it is done.
local function waitAll(step, zs, timeoutMs, judge, done)
    local recs = {}
    for _, z in ipairs(zs) do
        if alive(z) then recs[#recs + 1] = { z = z, x = z:getX(), y = z:getY() } end
    end
    if #recs == 0 then done() return end
    local started = getTimestampMs()
    local function check()
        local secs = (getTimestampMs() - started) / 1000
        local pending = 0
        local states = {}
        for _, r in ipairs(recs) do
            if not r.result then
                local z = r.z
                if not alive(z) then
                    r.result = "skip"
                    H.info("test", "SKIP  " .. step .. " " .. H.zid(z) .. ": dead or unloaded")
                else
                    local ok, kind, text = judge(z, secs)
                    if ok == nil then
                        pending = pending + 1
                        local st = tostring(Zombies.data(z).state)
                        states[st] = (states[st] or 0) + 1
                        H.debug("test", string.format("%s progress %s after %.0f s, hivelight state %s | ", step, H.zid(z), secs, st)
                            .. H.describe(z))
                    else
                        r.result = kind
                        countKind(step, kind)
                        record(step, ok)
                        H.info("test", (ok and "PASS" or "FAIL") .. "  " .. step .. " (" .. kind .. (text and (", " .. text) or "") .. ")"
                            .. string.format(" after %.0f s, walked %.1f tiles | ", secs, dist(r.x, r.y, z:getX(), z:getY())) .. H.describe(z))
                    end
                end
            end
        end
        if pending > 0 then
            local parts = {}
            for k, v in pairs(states) do parts[#parts + 1] = k .. " " .. v end
            H.info("test", string.format("%s: %d still on their way after %.0f s (%s)", step, pending, secs, table.concat(parts, ", ")))
        end
        if pending == 0 then done() return end
        if getTimestampMs() - started > timeoutMs then
            for _, r in ipairs(recs) do
                if not r.result then
                    r.result = "fail"
                    countKind(step, "timeout")
                    record(step, false)
                    H.info("test", "FAIL  " .. step .. " (not done in time, hivelight state " .. tostring(Zombies.data(r.z).state)
                        .. ", target " .. tostring(r.z:getTarget() ~= nil) .. ") | " .. H.describe(r.z))
                end
            end
            done()
            return
        end
        after(5000, check)
    end
    after(5000, check)
end

-- DAWN: Brain must put every zombie to bed (a zombie chasing the player is skipped by Brain on purpose).
steps.dawn = function(zs, done)
    forcePhase(Phase.DAWN)
    waitAll("dawn", zs, Test.DAWN_TIMEOUT_MS, function(z)
        local d = Zombies.data(z)
        if not (z:isUseless() and d.state == "sleep") then return nil end
        local reason = tostring(d.sleepReason)
        if indoors(z) then return true, reason == "arrived: breakin" and "broke in" or "inside", "reason: " .. reason end
        if reason == "arrived: wall" then return true, "wall", "reason: " .. reason end
        if string.find(reason, "^sitting") then return true, "sitting", "reason: " .. reason end
        return false, "outdoors, no shelter", "reason: " .. reason
    end, done)
end

-- DUSK: Brain must wake every zombie and walk the ones indoors out to the street.
steps.dusk = function(zs, done)
    forcePhase(Phase.DUSK)
    waitAll("dusk", zs, Test.DUSK_TIMEOUT_MS, function(z)
        local d = Zombies.data(z)
        -- StayInsideAtNight picked it to sleep through the night
        if d.stays and d.state == "sleep" and z:isUseless() then return true, "stays in tonight (StayInsideAtNight)" end
        if d.state ~= "roam" then return nil end
        if z:isUseless() then return false, "still useless" end
        return true, indoors(z) and "indoors" or "outdoors"
    end, done)
end

steps.api = function(zs, done)
    local API, Bus = H.API, H.Bus
    local z = zs[1]
    local function check(name, ok, detail)
        record("api", ok)
        H.info("test", (ok and "PASS" or "FAIL") .. "  api " .. name .. (detail and (": " .. detail) or ""))
    end
    check("VERSION >= 2", API.VERSION >= 2, "VERSION " .. tostring(API.VERSION))
    local any = function() return true end
    local p = getPlayer()
    -- nest filter refusing every building
    local refuseAll = function() return false end
    API.addNestFilter("self-test", refuseAll)
    local tx, why = Nests.roomSpot(p:getX(), p:getY(), any, p:getZ())
    Bus.off("NestFilter", refuseAll)
    check("addNestFilter", tx == nil and string.find(tostring(why), "refused") ~= nil, tostring(why))
    -- place filter refusing every square
    API.addPlaceFilter("self-test", refuseAll)
    tx, why = Nests.roomSpot(p:getX(), p:getY(), any, p:getZ())
    Bus.off("PlaceFilter", refuseAll)
    check("addPlaceFilter", tx == nil, tostring(why))
    -- a provider offering an empty square next to the player
    local offer
    for dx = -3, 3 do
        for dy = -3, 3 do
            local sq = getCell():getGridSquare(math.floor(p:getX()) + dx, math.floor(p:getY()) + dy, math.floor(p:getZ()))
            if not offer and (dx ~= 0 or dy ~= 0) and H.emptySquare(sq) then offer = sq end
        end
    end
    if offer then
        API.registerNestProvider("self-test", function() return offer, "test spot" end)
        local x, y, _, _, name, _, owner = Nests.roomSpot(p:getX(), p:getY(), any, p:getZ())
        for i = #Nests.providers, 1, -1 do
            if Nests.providers[i].owner == "self-test" then table.remove(Nests.providers, i) end
        end
        check("registerNestProvider", x == offer:getX() and y == offer:getY() and owner == "self-test", tostring(name))
    else
        H.info("test", "SKIP  api registerNestProvider: no empty square next to the player")
    end
    -- commands and state on a zombie
    local reasons = {}
    local onWake = function(zombie, reason) if zombie == z then reasons[#reasons + 1] = tostring(reason) end end
    API.onZombieWake("self-test", onWake)
    API.sleepZombie("self-test", z)
    after(1000, function()
        check("sleepZombie -> asleep", API.getZombieState(z) == "asleep", tostring(API.getZombieState(z)))
        API.wakeZombie("self-test", z, "self-test api")
        after(1000, function()
            Bus.off("ZombieWake", onWake)
            check("wakeZombie -> woken", API.getZombieState(z) == "woken", tostring(API.getZombieState(z)))
            check("onZombieWake reason", reasons[#reasons] == "self-test api", table.concat(reasons, ", "))
            done()
        end)
    end)
end

steps.reserve = function(zs, done)
    local z = zs[1]
    if not alive(z) then done() return end
    local Snapshot, Hibernate = H.Snapshot, H.Hibernate
    -- things a zombie may carry from birth, so that each kind is checked
    local knife = instanceItem("Base.KitchenKnife")
    if knife then z:setAttachedItem("Knife in Back", knife) end
    local key = instanceItem("Base.CarKey")
    if key then
        key:setKeyId(4242)
        key:setName("Hivelight test key")
        z:addItemToSpawnAtDeath(key)
    end
    z:getHumanVisual():setBlood(BloodBodyPartType.Head, 0.6)
    z:getHumanVisual():setHole(BloodBodyPartType.Torso_Upper)
    z:resetModelNextFrame()
    local x, y = z:getX(), z:getY()
    local rec = Hibernate.record(z)
    H.info("test", "reserve: taken out | " .. Snapshot.text(rec.s) .. " | " .. H.describe(z))
    z:removeFromWorld()
    z:removeFromSquare()
    local back, err = Hibernate.spawn(rec)
    if not back then
        record("reserve", false)
        H.info("test", "FAIL  reserve: could not bring it back: " .. tostring(err))
        done()
        return
    end
    Watch.add(back, "test")
    after(2000, function()
        if not alive(back) then
            H.info("test", "SKIP  reserve " .. H.zid(back) .. ": dead or unloaded")
            done()
            return
        end
        local now = Snapshot.take(back, true)
        Snapshot.giveDeathItems(back, now.drop)     -- the check took them out: back for its death
        local diffs = Snapshot.diff(rec.s, now)
        local moved = dist(x, y, back:getX(), back:getY())
        local ok = #diffs == 0 and moved < 1.5
        record("reserve", ok)
        H.info("test", (ok and "PASS" or "FAIL") .. string.format("  reserve: %d differences, %.1f tiles from its spot | ",
            #diffs, moved) .. Snapshot.text(now) .. " | " .. H.describe(back))
        for i = 1, math.min(#diffs, 30) do H.info("test", "  difference " .. diffs[i]) end
        H.info("test", "reserve: " .. Snapshot.statsText())
        done()
    end)
end

steps.clock = function(zs, done)
    forcePhase("clock")
    done()
end

local function restore(why)
    if Test.forcedPhase then forcePhase("clock") end
    Brain.setPaused(Test.wasPaused, why)
end

local function finish()
    local parts, short, ok = {}, {}, true
    for _, step in ipairs({ "sleep", "wake", "nest", "dawn", "dusk", "api", "reserve" }) do
        local r = Test.results[step]
        if r then
            local extra = {}
            for k, v in pairs(Test.kinds[step] or {}) do extra[#extra + 1] = k .. " " .. v end
            table.sort(extra)
            short[#short + 1] = step .. " " .. r.pass .. "/" .. r.total
            if r.pass < r.total then ok = false end
            parts[#parts + 1] = step .. " " .. r.pass .. "/" .. r.total .. (#extra > 0 and (" (" .. table.concat(extra, ", ") .. ")") or "")
        end
    end
    local text = "SELF-TEST RESULT: " .. (#parts > 0 and table.concat(parts, ", ") or "nothing tested")
    H.info("test", text)
    Test.outcomes[Test.kind] = { ok = ok and #short > 0, text = table.concat(short, ", ") }
    -- errors Hivelight caught this session (H.try), any place: a self-test can pass while a handler fails
    local errs = {}
    for where, n in pairs(H.errorCounts()) do errs[#errs + 1] = where .. " " .. n end
    table.sort(errs)
    H.info("test", "errors caught this session: " .. (#errs > 0 and table.concat(errs, ", ") or "none"))
    say(text)
    restore("self-test finished")
    Test.running = false
end

local function runSteps(zs, list, i)
    if i > #list then finish() return end
    H.info("test", "--- step " .. list[i] .. " ---")
    steps[list[i]](zs, function() runSteps(zs, list, i + 1) end)
end

function Test.run(kind)
    if Test.running then
        H.info("test", "self-test " .. tostring(kind) .. " NOT started: another self-test is still running, click again after its RESULT line")
        say("Self-test is already running")
        return
    end
    local zs = pick()
    if #zs == 0 then
        H.info("test", "no zombies within " .. Test.RADIUS .. " tiles, nothing to test")
        Test.outcomes[kind] = { none = true }
        say("No zombies within " .. Test.RADIUS .. " tiles")
        return
    end
    Test.running, Test.results, Test.kinds, Test.forcedPhase = true, {}, {}, false
    Test.kind, Test.startedAt = kind, getTimestampMs()
    Test.wasPaused = Brain.paused
    Brain.setPaused(kind ~= "phases", "self-test " .. kind)
    H.info("test", "START " .. kind .. " with " .. #zs .. " zombies, game speed " .. getGameSpeed()
        .. (isGamePaused() and ", GAME PAUSED" or ""))
    for _, z in ipairs(zs) do
        Watch.add(z, "test")
        H.info("test", "  subject " .. H.describe(z))
    end
    say("Self-test " .. kind .. " started (" .. #zs .. " zombies)")
    local list = { kind }
    if kind == "all" then list = { "sleep", "wake", "nest" }
    elseif kind == "phases" then list = { "dawn", "dusk", "clock" } end
    runSteps(zs, list, 1)
end

Events.OnTick.Add(function()
    if #Test.queue == 0 then return end
    local now = getTimestampMs()
    local due, rest = {}, {}
    for _, item in ipairs(Test.queue) do
        if now >= item.t then due[#due + 1] = item else rest[#rest + 1] = item end
    end
    Test.queue = rest
    for _, item in ipairs(due) do
        if not H.try("self-test", item.fn) then
            H.warn("test", "self-test aborted by the error above")
            Test.queue, Test.running = {}, false
            Test.outcomes[Test.kind] = { aborted = true }
            H.try("self-test restore", restore, "self-test aborted")
            return
        end
    end
end)

return Test
