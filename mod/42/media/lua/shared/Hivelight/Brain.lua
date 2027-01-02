-- Brain: drives zombies by the phase. A slice of the loaded zombies is checked every tick (round robin),
-- sized to the population and capped by a time budget, so a thousand zombies cost about as much per tick
-- as a hundred (each is just visited less often).
-- Runs only for zombies this Lua state decides for (Zombies.isOwnedHere: SP, or the MP owner client).
--
--   DAWN   each zombie, when the transition reaches its jitter (0..1), goes to a nest and sleeps
--   DAY    any zombie still awake (new, woken, came from elsewhere) goes to a nest and sleeps
--   DUSK   each sleeping zombie, at its jitter, wakes up; inside a building it goes out to the street
--   NIGHT  everyone still asleep wakes; zombies indoors go out; then they roam like vanilla zombies
--
-- "Goes" = walks if a player can see it; nobody can see it (H.hidden: far away, or not too close and not
-- in view) = it is moved there instantly (sandbox InstantWhenUnseen, default on). Test 11: the streets
-- filled with zombies walking in view of the player (waiting zombies woken when they came into sight,
-- zombies still walking home after a fast-forwarded dawn, 4 walks a second were not enough). Now nothing
-- walks unless someone sees it, and a zombie already asleep is never woken just because it is seen.
-- Fast-forward (H.fastForward, SP game speed 2+): every move is instant, seen or not (test 15: at speed 4 the
-- zombies walking in view needed game hours; dawn walkers were still out at noon).
--
-- Zombie states (Zombies.data(z).state):
--   awake    not handled yet / woken             homing   walking to a nest
--   sleep    asleep (useless)                    leaving  walking out to the street
--   roam     released for the night, vanilla behaviour
--
-- Stage 2 (Wake.lua): a woken zombie (noise, attacked, player close) stays awake for Zombies.WOKEN_MS
-- and as long as it chases someone, then goes back to a nest like any other.

require "Hivelight/Core"
require "Hivelight/Config"
require "Hivelight/Bus"
require "Hivelight/Phase"
require "Hivelight/State"
require "Hivelight/Zombies"
require "Hivelight/Nests"
require "Hivelight/Hibernate"
require "Hivelight/Refill"
local H = Hivelight
local Config, Bus, Phase, State, Zombies = H.Config, H.Bus, H.Phase, H.State, H.Zombies

local Brain = {
    SLICE_MIN = 16,             -- zombies checked per tick, at least ... (40 visited 70 zombies ~140 times a second)
    SLICE_ROUND_TICKS = 20,     -- ... and enough to visit every zombie within this many ticks
    BUDGET_MS = 2,              -- but stop for this tick after this much real time
    -- OnTick runs every frame. Test 84, no frame limit: 400-1000 frames a second, the same 9 sleepers were
    -- checked in each one, a quarter of the game's time. The regular check runs this often at most (every
    -- frame at 60 fps); newcomers and hiding them stay on every frame.
    SLICE_MS = 15,
    sliceAt = 0,                -- when the regular check may run next
    STARTS_MIN = 4,             -- new walks (pathfinding) per second, at least ...
    STARTS_MAX = 12,            -- ... growing with the population up to this
    PLACES_PER_TICK = 10,       -- instant moves per tick
    -- Burst (test 39): in daytime, with BURST_MIN or more newcomers near players, a tick may take this much.
    -- Rosewood: 680 zombies loaded awake in 2 s, Brain handled ~90 a second within 2 ms a tick, the car
    -- came closer meanwhile and up to 125 stood awake in sight, walking to nests in front of the player.
    BURST_MIN = 50,
    BURST_BUDGET_MS = 8,        -- ... and more with a longer queue: 4 + 1 ms per BURST_MS_PER newcomers,
    BURST_MAX_MS = 12,          -- up to this (test 41: 582 newcomers at once entering Muldraugh at 99 km/h)
    BURST_MS_PER = 40,
    BURST_PLACES = 40,
    budgetMs = 2,               -- this tick's budget and moves (BUDGET_MS / PLACES_PER_TICK, or the burst ones)
    placesMax = 10,
    burst = false,
    burstBacklog = 0,
    RECHECK_MS = 60000,         -- zombies asleep outdoors look for a better place this often
    PLACE_GRACE_MS = 20000,     -- in the first seconds of an SP game anything may be placed (screen fading in)
    PLACE_RETRY_MS = 3000,      -- no free room near it yet: try again this often ...
    PLACE_RETRY_SLOW_MS = 15000,-- ... and after PLACE_FAST_TRIES this often (it sleeps where it stands meanwhile)
    PLACE_FAST_TRIES = 20,
    PLACE_RETRY_UNLOADED_MS = 700, -- every room near it is not loaded yet (edge of the loaded area): soon
    UNLOADED_TRIES = 20,        -- ... this many times, then as above
    HIBERNATE_AFTER_UNLOADED = 2, -- no room (Hibernate on): out of the world at once, but rooms only not loaded
    HIBERNATE_WAIT_TILES = 50,  -- yet and farther than this from players: this many retries first
    HIBERNATE_GRACE_TRIES = 3,  -- in the start grace: hibernate after this many tries with rooms not loaded
    HIBERNATE_DRIVER_TILES = 150, -- a player in a vehicle this close: no waiting for rooms to load, hibernate
    DRIVE_PAST_TILES = 20,      -- asleep outdoors in sight of a player driving past: moved if this far ...
    DRIVE_SPEED_KMH = 25,       -- ... and the car this fast
    STAND_DRIVER_TILES = 120,   -- a player driving this close: a sitting zombie is moved sitting, not stood up first
    FRESH_DRIVE_TILES = 10,     -- a newcomer in sight of a player driving past: moved if this far (test 34)
    startedAt = nil,            -- first unpaused tick
    cursor = 0,
    paused = false,             -- debug menu / self-tests
    startsThisSecond = 0,
    secondStart = 0,
    placesThisTick = 0,
    population = 0,
    stats = {},                 -- decisions since the last summary, for the log
    phaseStats = {},            -- decisions since the phase began, for the chapter line
}
H.Brain = Brain

-- A body a player drags (B42 grapple) is a zombie "reanimated for grapple only" while it is dragged: a
-- corpse, never put to sleep, moved into a nest or woken (it would vanish from the player's hands).
local grappleFlag = nil     -- nil: not checked yet; false: this game version has no such method
local function draggedBody(zombie)
    if grappleFlag == nil then
        grappleFlag = pcall(function() return zombie:isReanimatedForGrappleOnly() end)
    end
    return grappleFlag and zombie:isReanimatedForGrappleOnly()
end

function Brain.isManaged(zombie)
    if not zombie or zombie:isDead() then return false end
    if zombie:isReanimatedPlayer() then return false end   -- dead players stay vanilla
    if draggedBody(zombie) then return false end
    -- the game's own fake dead (a "corpse" that rises when a player comes close, sandbox DisableFakeDead):
    -- left as the game made it; once it rises it is an awake zombie like any other.
    if zombie:isFakeDead() then return false end
    return Bus.allow("ZombieFilter", zombie)
end

-- A fake dead of the game made in the object of an unloaded sleeper keeps its sleep flag (as newcomers on
-- the street do, see wandersToday): it would lie there for good, whoever comes close. Without the flag it
-- is the game's again. The same for a lying sleeper from a save of the 0.7.0 test builds.
local function freeFakeDead(zombie)
    if not zombie:isUseless() or not zombie:isFakeDead() or zombie:isDead() or draggedBody(zombie)
        or not Bus.allow("ZombieFilter", zombie) then return end
    zombie:setUseless(false)
    Brain.count("fake dead of the game: leftover sleep flag taken off")
end

local function count(key)
    Brain.stats[key] = (Brain.stats[key] or 0) + 1
    Brain.phaseStats[key] = (Brain.phaseStats[key] or 0) + 1
end
Brain.count = count

-- Count a waiting condition once per zombie (not on every visit: test 12 showed "10318" for a few
-- dozen zombies), again only when the condition changes.
local function countOnce(d, key)
    if d.counted == key then return end
    d.counted = key
    count(key)
end

-- Rate limit for anything that starts pathfinding.
local function canStart()
    local now = getTimestampMs()
    if now - Brain.secondStart >= 1000 then
        Brain.secondStart, Brain.startsThisSecond = now, 0
    end
    local limit = math.max(Brain.STARTS_MIN, math.min(Brain.STARTS_MAX, math.ceil(Brain.population / 40)))
    if Brain.startsThisSecond >= limit then
        if Brain.startsThisSecond == limit then
            count("seconds at the walk rate limit")
            Brain.startsThisSecond = Brain.startsThisSecond + 1   -- count each second once
        end
        return false
    end
    Brain.startsThisSecond = Brain.startsThisSecond + 1
    return true
end

-- also stops when the tick's time budget is spent: one move can take a few ms (searching rooms in a dozen
-- buildings), test 16 had ticks of 10-19 ms with 10 moves allowed per tick
local function canPlace()
    if Brain.placesThisTick >= Brain.placesMax then return false end
    if Brain.tickStart and getTimestampMs() - Brain.tickStart >= Brain.budgetMs then return false end
    Brain.placesThisTick = Brain.placesThisTick + 1
    return true
end

local indoors = Zombies.isIndoors

local function inGrace(now)
    return not isClient() and Brain.startedAt ~= nil and now - Brain.startedAt < Brain.PLACE_GRACE_MS
end

-- Just loaded (test 52, Louisville checkpoint): the game loaded zombies in plain sight of the car, by the
-- hundred (760 "appeared awake in sight" in one drive). Kept where they popped in, they lay on the road by
-- hundreds (the rooms near were full), the car's noise got them up and over 100 chased it. A zombie the
-- game has only just made was never seen before: moved at once (into a room, or out of the world until dusk
-- if there is none), it simply never appears. Not right by a player (FRESH_DRIVE_TILES), nor one chasing.
Brain.JUST_LOADED_MS = 2000
-- With a player in a vehicle near, longer (test 56, the Louisville checkpoint): Brain was behind (1600
-- loaded in 10 s, 870 ticks over the budget), the car slowed under DRIVE_SPEED_KMH at the gate, and 87
-- zombies it reached a few seconds after they loaded were already in sight: they stood asleep on the
-- road until the player left, some were woken by the car.
Brain.JUST_LOADED_DRIVER_MS = 6000
-- Right by a player too, if the game made it only this long ago (test 65, the Louisville checkpoint): with
-- the car standing at the gate the game made the crowd real around it, 40 zombies 1-9 tiles from the car
-- in 0.5 s. Kept where they appeared (closer than FRESH_DRIVE_TILES), the car's noise woke them at 2-4
-- tiles: 123 chased it. One gone in the frames it appeared in is a flicker; a crowd standing up is not.
Brain.JUST_CREATED_NEAR_MS = 200
local bornAt = setmetatable({}, { __mode = "k" })
-- Hidden until Brain has looked at it (test 68: "zombies appear for milliseconds and vanish"). The game
-- fades a new character in from transparent at ~0.28 a frame (IsoObject.updateAlpha), fully drawn in ~4
-- frames; Brain moves one that appeared in sight 1-5 ticks later, so it was seen and gone. By day a zombie
-- the game makes is kept transparent (alpha set to 0 in OnTick, which runs after IsoWorld.update and before
-- the frame is drawn) until its first think: then one that stays fades in as usual, one that goes is never
-- drawn. HIDE_MAX_MS at most, in case nothing reaches it. One queued for the reserve stays hidden until it
-- is gone, HIDE_LEAVING_MS at most (test 104, the Louisville gate at 90 km/h: ~600 in the queue for up to
-- 3 s, 939 were shown after the first second and then vanished).
local hiddenAt = setmetatable({}, { __mode = "k" })
local unstackAt = setmetatable({}, { __mode = "k" })     -- next shared-tile check of a sleeper (Zombies.unstack)
Brain.UNSTACK_RETRY_MS = 30000
Brain.UNSTACK_MOVE_RETRY_MS = 300000    -- no other room either: full around here, not again for a while
Brain.UNSTACK_MOVE_EVERY_MS = 500       -- a room search each: one at a time, the others ask again in a second
local unstackMoveAt = 0
Brain.HIDE_MAX_MS = 1000
Brain.HIDE_LEAVING_MS = 15000
Brain.hiddenNow = 0
function Brain.isHidden(zombie) return hiddenAt[zombie] ~= nil end
local function keepHidden(now)
    local n = 0
    for z, t in pairs(hiddenAt) do
        -- never an invisible zombie going for someone
        local late = now - t > (H.Hibernate.gone[z] and Brain.HIDE_LEAVING_MS or Brain.HIDE_MAX_MS)
        if late or z:isDead() or not z:getCurrentSquare() or z:getTarget() then
            hiddenAt[z] = nil
            if late then count("hidden when created: nothing decided in time, shown") end
        else
            pcall(function() z:setAlphaAndTarget(0) end)
            n = n + 1
        end
    end
    Brain.hiddenNow = n
end
-- A player in a vehicle (any speed) within this many tiles.
local function inVehicleNear(zombie, tiles)
    for _, p in ipairs(H.players()) do
        if p:getVehicle() and math.abs(p:getX() - zombie:getX()) < tiles and math.abs(p:getY() - zombie:getY()) < tiles then
            return true
        end
    end
    return false
end

local function justLoaded(zombie, now)
    local t = bornAt[zombie]
    if not t or zombie:getTarget() then return false end
    if now - t > Brain.JUST_LOADED_MS and (now - t > Brain.JUST_LOADED_DRIVER_MS
        or not inVehicleNear(zombie, Brain.HIBERNATE_DRIVER_TILES)) then return false end
    if H.nearestPlayerDist(zombie:getX(), zombie:getY()) >= Brain.FRESH_DRIVE_TILES then return true end
    return now - t <= Brain.JUST_CREATED_NEAR_MS
end
local function justAppearedNear(zombie)
    return H.nearestPlayerDist(zombie:getX(), zombie:getY()) < Brain.FRESH_DRIVE_TILES
end

-- May this zombie be moved instantly now?
local function instantAllowed(d, now)
    if Config.get("InstantWhenUnseen") then return true end
    -- old behaviour (option off): only zombies seen for the first time in daytime, StartInNests
    return Config.get("StartInNests") and d.state == "awake" and not d.placeDone and not d.woken
end

-- A player drives fast within STAND_DRIVER_TILES. Standing up takes seconds with the sleep flag off, the
-- car covers 30 tiles a second: test 32, entering Riverside, 173 sitting zombies stood up in 10 s, the car
-- came into sight before they were moved, 54 walked to a nest in front of the player and some chased it.
local function driverNear(zombie)
    for _, p in ipairs(H.players()) do
        local v = p:getVehicle()
        if v and math.abs(v:getCurrentSpeedKmHour()) >= Brain.DRIVE_SPEED_KMH
            and math.abs(p:getX() - zombie:getX()) <= Brain.STAND_DRIVER_TILES
            and math.abs(p:getY() - zombie:getY()) <= Brain.STAND_DRIVER_TILES then
            return true
        end
    end
    return false
end

-- A sitting zombie is stood up before an instant move: moved as it was, it sat in the middle of a room
-- floor or on the road at night (test 13: 140 moves of sitting zombies). true = wait (standing up),
-- false = go on (it stands, or it would not get up: then it is moved as it is).
local function standUpFirst(zombie, d, now)
    if not Zombies.isSitting(zombie) then
        d.standUntil = nil
        return false
    end
    if not d.standUntil and driverNear(zombie) then
        count("sitting: moved sitting, a player drives close (no time to stand up)")
        return false
    end
    -- outdoors with a player in a vehicle near, at any speed (test 56: at the Louisville gate the car
    -- crawled at 5-20 km/h, sitters stood up awake for seconds, some came into sight first)
    if not d.standUntil and not Zombies.isIndoors(zombie) and inVehicleNear(zombie, Brain.HIBERNATE_DRIVER_TILES) then
        count("sitting: moved sitting, a player in a vehicle near")
        return false
    end
    -- outdoors and only just made by the game (test 66, the Louisville gate on foot): the game sat new
    -- zombies against the walls 9-32 tiles from the player who had just left the car; stood up to be moved
    -- they were awake for seconds, 61 came into sight first and stood asleep there, some went for the player
    if not d.standUntil and not Zombies.isIndoors(zombie) and bornAt[zombie]
        and now - bornAt[zombie] <= Brain.JUST_LOADED_DRIVER_MS then
        count("sitting: moved sitting, just loaded")
        return false
    end
    if not d.standUntil then
        zombie:setUseless(false)
        zombie:setTurnAlertedValues(math.floor(zombie:getX()) + 1, math.floor(zombie:getY()))
        d.standUntil = now + Zombies.GETUP_MS
        countOnce(d, "sitting: standing up before it is moved")
        return true
    end
    if now < d.standUntil then return true end
    d.standUntil = nil
    count("sitting: did not stand up, moved sitting")
    return false
end

-- A sleeper that sits in the middle of a room (test 107: loaded sitting, moved as it was into a full
-- bedroom with no free wall square, 34 in one game; the player saw one). Unseen, it gets up and sleeps
-- standing. Only "alerted" gets a sitting zombie up, and that needs the sleep flag off for GETUP_MS.
-- true = getting up, nothing else to decide about it now.
local function fixSeat(zombie, d, now)
    local up = d.seatUntil
    if not up and d.standUntil then return false end        -- standing up to be moved anyway
    if zombie:getTarget() then
        d.badSeat, d.seatUntil = nil, nil
        if up then d.standUntil = nil end                   -- awake and after someone: thinkOne wakes it
        return false
    end
    local done = not Zombies.isSitting(zombie)
    local seen = not H.unwatched(zombie:getCurrentSquare())
    if up then
        if not done and not seen and now < up then return true end
        d.seatUntil, d.standUntil = nil, nil
        zombie:setUseless(true)
        Zombies.stopMoving(zombie)
        -- came into sight half way: again later, unseen
        if done or not seen then d.badSeat = nil end
        count(done and "sat away from a wall: stands now" or seen and "sat away from a wall: came into sight, later"
            or "sat away from a wall: would not get up")
        return false
    end
    if done then
        d.badSeat = nil
        return false
    end
    if seen or driverNear(zombie) then return false end
    if Zombies.reseat(zombie, d) then
        count("sat away from a wall: to a wall now")
        return false
    end
    d.seatUntil = now + Zombies.GETUP_MS
    d.standUntil = d.seatUntil                              -- the flag is off on purpose
    zombie:setUseless(false)
    zombie:setTurnAlertedValues(math.floor(zombie:getX()) + 1, math.floor(zombie:getY()))
    return true
end

-- Daytime, outdoors, nobody sees it: into a nest now. No free room: it sleeps where it stands and is
-- tried again later (test 11: woken when they came into sight, 18 of them walked at the player).
-- true = handled (placed, waiting or retry not due).
local function graceOk(sq)
    return H.nearestPlayerDist(sq:getX() + 0.5, sq:getY() + 0.5) >= H.SIGHT.NEAR
end

-- Urgent (test 64, Louisville checkpoint): the game put reused zombie objects on the road 23 tiles ahead
-- of the car; Brain decided to move them, but that tick had no move left (hundreds placed unseen farther
-- away). When it came back to them the car was closer than FRESH_DRIVE_TILES and the load time was gone:
-- they stood asleep in sight, two were woken by the car at 2-3 tiles and chased it. A zombie in sight of a
-- car that was to be moved and got no move goes first next tick, its load time kept.
local urgent, urgentSet = {}, setmetatable({}, { __mode = "k" })
local function urgentPush(zombie)
    if urgentSet[zombie] then return end
    urgentSet[zombie] = true
    urgent[#urgent + 1] = zombie
end

-- A newcomer outdoors that got no move this tick, unseen: back among the newcomers (nearest first), hidden
-- meanwhile. Test 104, Louisville at 100 km/h with 900 loaded: looked at once, the tick's time just over, it
-- was no newcomer any more and waited 1-5 s for the regular round; the car came close, ~50 stood asleep there.
local born = {}                                         -- newcomers, see onZombieCreate
local againSet = setmetatable({}, { __mode = "k" })
local function againPush(zombie, now)
    if againSet[zombie] or not bornAt[zombie] or now - bornAt[zombie] > Brain.JUST_LOADED_DRIVER_MS then return end
    againSet[zombie] = true
    born[#born + 1] = zombie
    count("newcomer, no move left this tick: again next tick")
end

local function placeOrWait(zombie, d, now, why)
    if d.placeRetryAt and now < d.placeRetryAt then return true end
    if standUpFirst(zombie, d, now) then return true end
    if not canPlace() then
        -- on foot too (test 66: a reused object appeared 2 tiles from a player who had just left the car,
        -- got no move that tick and was woken by the running engine 0.2 s later)
        if not Zombies.isIndoors(zombie) and not H.unwatched(zombie:getCurrentSquare()) then
            -- not handled yet: still "just loaded" when its turn comes (not one right by a player: that
            -- one may go only in the frames it appeared in, JUST_CREATED_NEAR_MS)
            if not justAppearedNear(zombie) then bornAt[zombie] = now end
            if not urgentSet[zombie] then count("in sight, no move left this tick: first next tick") end
            urgentPush(zombie)
        elseif not Zombies.isIndoors(zombie) then
            againPush(zombie, now)
        end
        return true
    end
    local grace = inGrace(now)
    -- the start grace ignores sight (the screen fades in), but never right by a player (test 40: in the
    -- grace, 17 s into the game, zombies were moved into rooms 2-4 tiles from the player)
    local ok = grace and graceOk or H.unwatched
    -- packing (tiles shared) while some rooms near are not loaded: never in the start grace, when the
    -- world is still loading (test 40: 96 packed into one kitchen at game start). Later at once: test 41
    -- waited PACK_AFTER_TRIES tries (~3 s) at Rosewood, the car came into sight meanwhile, up to 351
    -- sleepers stood waiting for a room again.
    local mayPack = not grace
    local t0 = getTimestampMs()
    local done, reason = Zombies.placeInNest(zombie, grace and "game start" or why, ok, mayPack)
    local spent = getTimestampMs() - t0
    if spent >= 5 then
        count("slow moves (5 ms or more)")
        H.debug("perf", string.format("slow move into a nest: %d ms, %s%s | ", spent, done and "placed" or "no room: ",
            done and "" or tostring(reason)) .. H.describeDebug(zombie))
    end
    d.counted = nil
    -- no room at all: out of the world until dusk (Hibernate.lua), never in the start grace (the world is
    -- still loading) and never in sight unless a player drives past (as for a move)
    -- A zombie far from every player whose rooms are only not loaded yet waits a little first: they may
    -- load before the player comes close (most "placed after waiting for a room" in towns).
    -- Not while a player drives near (test 55, the Louisville checkpoint at 5-30 km/h): Brain was behind
    -- (3000 zombies loaded), the retries came seconds late, the car was close by then, hundreds waited
    -- asleep on the road in sight and the car woke them at 3-4 tiles: up to 230 chased it.
    local waitFirst = H.Nests.lastUnloadedOnly and (d.unloadedTries or 0) < Brain.HIBERNATE_AFTER_UNLOADED
        and H.nearestPlayerDist(zombie:getX(), zombie:getY()) > Brain.HIBERNATE_WAIT_TILES
        and not inVehicleNear(zombie, Brain.HIBERNATE_DRIVER_TILES)
    -- In the start grace the world is still loading: rooms near the start came in only 15-20 s later
    -- (test 43: 64 zombies waited on the street, 10 of them were still in sight when the grace ended and
    -- stood there until the player walked away). A few tries, then hibernate, while the screen fades in.
    local graceHibernate = grace and (d.unloadedTries or 0) >= Brain.HIBERNATE_GRACE_TRIES
        and H.nearestPlayerDist(zombie:getX(), zombie:getY()) >= H.SIGHT.NEAR
    if not done and (not grace or graceHibernate) and not waitFirst and H.Hibernate.allowed(zombie) then
        H.Hibernate.put(zombie, why .. ": " .. tostring(reason))
        count("hibernated: no room near, back at dusk")
        return true
    end
    if done then
        d.placeDone = true
        count(grace and "placed in a nest at game start" or ("placed in a nest: " .. why))
        if d.placeTries or d.unloadedTries then count("placed after waiting for a room") end
        d.placeTries, d.placeRetryAt, d.unloadedTries = nil, nil, nil
        return true
    end
    -- test 31: driving into Riverside, zombies ~80 tiles ahead found only rooms not loaded yet, slept on the
    -- road and were tried again 3 s later, when the car had come 90 tiles closer and they were in sight:
    -- crowds asleep on the streets. Rooms load as the player comes closer: try again soon.
    if H.Nests.lastUnloadedOnly and (d.unloadedTries or 0) < Brain.UNLOADED_TRIES then
        d.unloadedTries = (d.unloadedTries or 0) + 1
        d.placeRetryAt = now + Brain.PLACE_RETRY_UNLOADED_MS
        if d.unloadedTries == 1 then count("no room loaded near it yet (edge of the loaded area), trying again soon") end
    else
        d.placeTries = (d.placeTries or 0) + 1
        d.placeRetryAt = now + (d.placeTries < Brain.PLACE_FAST_TRIES and Brain.PLACE_RETRY_MS or Brain.PLACE_RETRY_SLOW_MS)
    end
    if not zombie:isUseless() then
        -- asleep while it waits: awake, it heard the player running and set off towards the noise
        zombie:setUseless(true)
        local pfb = zombie:getPathFindBehavior2()
        if pfb then pfb:cancel() end
        d.adopted = true    -- not a zombie "loaded asleep" for think()
    end
    -- asleep while it waits, though not "sleep" in our data: other mods must leave the flag alone (test
    -- 36: Bandits cleared it, Compat/Bandits guarded only state "sleep"; at Rosewood prison hundreds
    -- waiting for a room stood awake in the yard, 358 to 649 awake outdoors within 70 tiles of the car)
    d.waitAsleep = true
    if (d.placeTries or 0) > 0 and (d.placeTries == 1 or d.placeTries % 10 == 0) then
        count("no free room yet, asleep where it stands")
        H.debug("place", H.zid(zombie) .. " no room to move into (try " .. d.placeTries .. "): " .. tostring(reason)
            .. ", asleep where it stands | " .. H.describeDebug(zombie))
    end
    return true
end

-- Asleep outdoors (at a wall, gave up, waiting for a room): a better place now? Unseen: moved into a
-- room. In sight: it stays asleep (waking it in front of the player is worse), or, after RECHECK_MS,
-- walks to an open building if one is near.
-- Every player who can see this zombie drives past in a car, fast, and it is not close: a sleeper standing
-- on the road vanishing at that distance goes unnoticed, a crowd of them standing there does not (test 31).
local function drivingPast(zombie, minTiles)
    minTiles = minTiles or Brain.DRIVE_PAST_TILES
    local any = false
    for _, p in ipairs(H.players()) do
        local dist = math.sqrt((p:getX() - zombie:getX()) ^ 2 + (p:getY() - zombie:getY()) ^ 2)
        if dist < H.SIGHT.FAR then
            local v = p:getVehicle()
            if not v or dist < minTiles or math.abs(v:getCurrentSpeedKmHour()) < Brain.DRIVE_SPEED_KMH then
                return false
            end
            any = true
        end
    end
    return any
end

-- Indoors, but in a room with no way in or out (Nests.roomSealed): the game spawns zombies there too,
-- and older versions put them there (test 43, a zombie inside a pillar). Handled like one outdoors. The same
-- for a tile with nothing above it: a roof or a balcony the map calls a room (H.openSky, test 101).
local function inSealedRoom(zombie)
    local sq = zombie:getCurrentSquare()
    local room = sq and sq:getRoom()
    local def = room and room:getRoomDef()
    return def ~= nil and (H.openSky(sq) or H.Nests.roomSealed(def) == true)
end
local function properlyIndoors(zombie)
    return indoors(zombie) and not inSealedRoom(zombie)
end

local function recheck(zombie, d, phase, now)
    if zombie:getTarget() or d.providedNest then return end
    if indoors(zombie) then
        if not inSealedRoom(zombie) then return end
        if instantAllowed(d, now) and H.unwatched(zombie:getCurrentSquare()) then
            placeOrWait(zombie, d, now, H.openSky(zombie:getCurrentSquare()) and "asleep on a roof"
                or "asleep in a room with no way in or out")
        end
        return
    end
    if instantAllowed(d, now) and H.unwatched(zombie:getCurrentSquare()) then
        placeOrWait(zombie, d, now, "asleep outdoors, " .. H.unwatchedWhy(zombie:getCurrentSquare()))
        return
    end
    if instantAllowed(d, now) and zombie:isUseless() and drivingPast(zombie) then
        placeOrWait(zombie, d, now, "asleep outdoors, a player drives past")
        return
    end
    if instantAllowed(d, now) and justLoaded(zombie, now) then
        placeOrWait(zombie, d, now, "asleep outdoors, just loaded")
        return
    end
    if not d.sleepReason then return end
    if now - (d.sleptAt or 0) < Brain.RECHECK_MS * (1 + d.jitter) then return end
    if not canStart() then return end
    d.sleptAt = now     -- next check in RECHECK_MS again
    local plan = H.Nests.planFor(zombie:getX(), zombie:getY(), nil, zombie:getZ(), true)
    if not plan then
        count("rechecked, still no open building")
        return
    end
    count("woken for a better nest")
    H.debug("brain", "phase " .. phase .. ": asleep outdoors (" .. tostring(d.sleepReason) .. "), open building found | " .. H.describeDebug(zombie))
    Zombies.walkPlan(zombie, plan, "phase " .. phase .. ", better nest")
end

-- The roll of a zombie for a day or a night, 0-99, the same every time it is asked (test 82). The game drops
-- our data when the zombie's chunk unloads: rolled anew at every return, 58 daytime wanderers were down to
-- none by 13:00, each put to bed when the player came back. What the game does keep is the persistent
-- outfit number (outfit and one of 500 seeds), so the roll is made from it. Bit 15 says that the hat fell
-- off and is left out. Two zombies with one number roll alike; without a number the roll is random.
local ROLL_P = 1000003    -- prime; its square stays exact in a double
local function steadyRoll(zombie, key, salt)
    local id = zombie:getPersistentOutfitID()
    if not id or id == 0 then return ZombRand(100) end
    if id < 0 then id = id + 4294967296 end
    if id % 65536 >= 32768 then id = id - 32768 end
    local h = (id % ROLL_P + (key % 10007) * 97 + salt) % ROLL_P
    for i = 1, 3 do h = (h * h + h * 31 + id % 9973 + i) % ROLL_P end
    return h % 100
end

-- DaytimeWanderers (2026-12-17, the author: a few awake by day keep the day from being safe): a share of
-- the zombies awake at dawn does not go to sleep that day and roams as at night (state "wander"). Rolled
-- once per zombie per calendar day (steadyRoll), like StayInsideAtNight; sleepers in nests are never chosen
-- (no waking anyone). At dusk a wanderer is a night roamer like the rest.
-- Street only (test 77): one chosen inside a closed shop heard the player run past and thumped the door
-- from inside, "a zombie behind walls and doors woke up". Indoors it sleeps like the rest, and a wanderer
-- that walks into a building falls asleep there.
local function dayKey()
    local gt = getGameTime()
    return gt:getYear() * 400 + gt:getMonth() * 32 + gt:getDay()
end

-- Test 89: wanderers were only found around the start: 61, then none after 40 minutes of walking about. A
-- zombie loaded on the street mostly comes in an object of an unloaded sleeper, whose sleep flag the game
-- does not clear (IsoZombie.resetForReuse), and was taken for a sleeper. Such a newcomer (d.streetKey, the
-- day it was loaded) is rolled too, and gets up only where nobody sees it or before it is shown.
local function wandersToday(zombie, d)
    local percent = Config.get("DaytimeWanderers") or 0
    if percent <= 0 or indoors(zombie) then return false end
    local key = dayKey()
    if zombie:isUseless() and not (d.streetKey == key
        and (hiddenAt[zombie] or H.unwatched(zombie:getCurrentSquare()))) then return false end
    if d.wanderKey ~= key then
        d.wanderKey, d.wanders = key, steadyRoll(zombie, key, 11) < percent
        if d.wanders then count("wanders today (DaytimeWanderers)") end
    end
    return d.wanders == true
end

local function toNest(zombie, d, phase, now)
    if d.state == "homing" then return end
    if d.state == "sleep" then
        recheck(zombie, d, phase, now)
        return
    end
    -- Game start (test 50): a zombie the game made awake on the street saw the player in the first half
    -- second, before Brain's first pass reached it, chased them for 4 minutes and stood under their window.
    -- The player gave it no reason (the screen is still fading in): in the start grace one that is not close
    -- (graceOk) forgets them and is put away like the rest. Later a chasing zombie is left alone as before.
    local sq = zombie:getCurrentSquare()
    if zombie:getTarget() and not d.woken and sq and inGrace(now) and graceOk(sq) then
        zombie:setTarget(nil)
        Zombies.stopMoving(zombie)
        count("game start: saw a player before Brain reached it, forgets them")
        if H.Log.verbose() then
            H.debug("brain", "game start: chasing before Brain reached it, not close: forgets the player | " .. H.describeDebug(zombie))
        end
    end
    if d.wokenUntil then
        -- fast-forward: WOKEN_MS is real time, at speed 4 that is an hour of game time on the street (test 18)
        if (now < d.wokenUntil and not H.fastForward()) or zombie:getTarget() then
            countOnce(d, "awake: woken by " .. tostring(d.woken))
            return
        end
        d.woken, d.wokenUntil = nil, nil
    end
    if wandersToday(zombie, d) then
        if d.state ~= "wander" then
            Zombies.release(zombie, "wanders by day (DaytimeWanderers)")
            d.state = "wander"
        end
        countOnce(d, "wandering by day (DaytimeWanderers)")
        return
    end
    -- dawn: zombies a player can see set off at once (they walk, and need the whole transition: test 13,
    -- fast-forwarded dawn, 82 still walking home in view in daytime); unseen ones at their jitter. One asleep
    -- already (loaded so, or waiting for a room) does not wait: it only stood asleep in the street until the
    -- player came close enough to see it, and then it could not be moved (test 102: 50 of 95 at one dawn).
    -- Nor does one just stood up to be moved (standUpFirst takes the sleep flag off)
    if phase == Phase.DAWN and not zombie:isUseless() and not d.standUntil and Phase.progress(Phase.DAWN) < d.jitter
        and H.unwatched(zombie:getCurrentSquare()) then return end
    if zombie:getTarget() then
        countOnce(d, "busy chasing")
        return
    end
    if Zombies.isBusy(zombie) then
        -- thumping a door, climbing, lunging: put to sleep now it went on doing it "asleep" (test 12)
        countOnce(d, "busy (" .. tostring(zombie:getCurrentStateName()) .. "), later")
        return
    end
    if not Bus.allow("SleepVeto", zombie) then
        count("sleep vetoed")
        return
    end
    if properlyIndoors(zombie) then
        if Zombies.isSitting(zombie) then
            Zombies.sleep(zombie, "sitting: resting in place, indoors")
        elseif Zombies.stepAside(zombie) then
            count("its tile is taken: walks to a free one")
            return
        else
            Zombies.sleep(zombie, "arrived: already inside")
        end
        count("asleep where it was, indoors")
        return
    end
    -- outdoors
    -- a newcomer (Brain has not looked at it before) loaded in sight of a player driving fast: the game
    -- loads zombies as the car comes, at 30 ticks a second some appear right by the road; walking to a
    -- house in sight they saw the car and chased it (test 34: 95 walked off in sight in 10 s, 30 chased)
    -- unseen first: the in-sight reasons are named only when they were needed (test 53: 806 moves labelled
    -- "just loaded" were all 60+ tiles away, unseen anyway)
    sq = zombie:getCurrentSquare()
    local unseen = H.unwatched(sq)
    local drivePast = not unseen and Brain.freshNow and drivingPast(zombie, Brain.FRESH_DRIVE_TILES)
    -- justLoaded without Brain.freshNow (test 61): it checks the load time itself, and a newcomer reached
    -- by the regular slice before the newcomer queue was left asleep in sight ("waits until unseen")
    local freshPast = drivePast or (not unseen and justLoaded(zombie, now))
    if instantAllowed(d, now) and (inGrace(now) or freshPast or unseen) then
        local how = unseen and H.unwatchedWhy(sq) or drivePast and "just loaded, a player drives past"
            or freshPast and (justAppearedNear(zombie) and "just appeared right by a player" or "just loaded")
            or H.unwatchedWhy(sq)
        placeOrWait(zombie, d, now, d.state == "roam" and ("back from the night, " .. how) or how)
        return
    end
    if instantAllowed(d, now) and zombie:isUseless() and drivingPast(zombie) then
        placeOrWait(zombie, d, now, "asleep outdoors, a player drives past")
        return
    end
    if zombie:isUseless() then
        -- asleep (waiting for a room, or loaded asleep) and in sight: never wake it in front of the player
        countOnce(d, "asleep outdoors in sight, waits until unseen")
        return
    end
    -- Made real by the game awake, in sight, by day (popman spawns 30-35 tiles away): asleep where it
    -- stands, moved once unseen. Test 43: two such zombies walked 34 tiles in front of the player to the
    -- house next to them ("nest 1/2" on screen). Zombies already placed once (woken ones) still walk home,
    -- and so do night roamers: a day that comes without a dawn (forced, or TransitionMinutes 0) put 26 of
    -- them to sleep standing in the road (test 85).
    if phase == Phase.DAY and not d.placeDone and d.state ~= "roam" and instantAllowed(d, now) then
        zombie:setUseless(true)
        Zombies.stopMoving(zombie)
        d.adopted, d.waitAsleep = true, true
        countOnce(d, "appeared awake in sight: asleep where it stands until unseen")
        return
    end
    d.placeDone = true      -- seen awake: it walks, and StartInNests no longer applies to it
    if not canStart() then return end
    count("walking to a nest (in sight)")
    H.debug("brain", "phase " .. phase .. ": to nest on foot, a player can see it (was " .. tostring(d.state) .. ") | " .. H.describeDebug(zombie))
    Zombies.apply(zombie, "nest", "phase " .. phase)
end

-- StayInsideAtNight: a share of the sleepers indoors sleeps through the night (the tester: "not all of
-- them should go out, leave some 20% in the houses"). Rolled once per zombie per night (steadyRoll),
-- so a reload or a second look gives the same answer. The night is named by the calendar day of its dusk
-- (hours before noon belong to the night before).
local function nightKey()
    local gt = getGameTime()
    local key = gt:getYear() * 400 + gt:getMonth() * 32 + gt:getDay()
    if gt:getTimeOfDay() < 12 then key = key - 1 end
    return key
end

local function staysInside(zombie, d)
    local percent = Config.get("StayInsideAtNight") or 0
    if percent <= 0 or d.state ~= "sleep" or not zombie:isUseless() or not indoors(zombie) then return false end
    local key = nightKey()
    if d.stayKey ~= key then
        d.stayKey, d.stays = key, steadyRoll(zombie, key, 5003) < percent
        if d.stays then count("stays in tonight (StayInsideAtNight)") end
    end
    return d.stays == true
end

local function toStreet(zombie, d, phase, now)
    if d.state == "wander" then d.state = "roam" end    -- a daytime wanderer: a night roamer from dusk
    if d.state == "roam" or d.state == "leaving" then return end
    -- awake and climbing, falling, burning, held by a player: later (a sleeper is never busy)
    if not zombie:isUseless() and Zombies.isBusy(zombie) then
        countOnce(d, "busy (" .. tostring(zombie:getCurrentStateName()) .. "), later")
        return
    end
    if staysInside(zombie, d) then return end
    if d.state == "sleep" or d.state == "homing" then
        if phase == Phase.DUSK and Phase.progress(Phase.DUSK) < d.jitter then return end
    end
    local inside = indoors(zombie)
    if inside and Config.get("InstantWhenUnseen") and H.unwatched(zombie:getCurrentSquare()) then
        if standUpFirst(zombie, d, now) or not canPlace() then return end
        local how = H.unwatchedWhy(zombie:getCurrentSquare())
        Zombies.wake(zombie, "phase " .. phase)
        local done, reason = Zombies.placeOutside(zombie, "phase " .. phase .. ", " .. how, H.unwatched)
        if done then
            count("moved out to the street, " .. how)
            return
        end
        count("no unseen street tile, walking out")
        H.debug("place", H.zid(zombie) .. " cannot move out: " .. tostring(reason) .. " | " .. H.describeDebug(zombie))
    end
    if inside and not canStart() then return end
    if d.state == "sleep" or d.state == "homing" then
        count("woken by phase")
        Zombies.wake(zombie, "phase " .. phase)
    end
    if inside then
        count("walking out (in sight)")
        H.debug("brain", "phase " .. phase .. ": leaving the building on foot | " .. H.describeDebug(zombie))
        Zombies.apply(zombie, "leave", "phase " .. phase)
    else
        count("released outdoors")
        Zombies.release(zombie, "phase " .. phase .. ", outdoors")
    end
end

-- Zombies Brain has looked at, with where it last saw them (newcomers first, below). By position too: the
-- game reuses zombie objects, a "new" zombie loaded ahead of a car is often an old object far away.
local seenX = setmetatable({}, { __mode = "k" })
local seenY = setmetatable({}, { __mode = "k" })

function Brain.think(zombie, phase)
    if H.Hibernate.gone[zombie] then return end     -- leaving the world at the end of this tick
    local d = Zombies.data(zombie)
    local now = getTimestampMs()
    -- loaded just now without OnZombieCreate: the game reuses zombie objects, one that comes back far from
    -- where Brain last saw it (or one never seen and never created) counts as loaded now. Test 61, the
    -- Louisville gate: 19 such zombies appeared 10-25 tiles ahead of the stopped car with an old load time,
    -- were not "just loaded" and stood asleep in sight.
    local sx = seenX[zombie]
    if sx then
        local dx, dy = zombie:getX() - sx, zombie:getY() - seenY[zombie]
        if dx * dx + dy * dy > Brain.FRESH_MOVED_TILES * Brain.FRESH_MOVED_TILES then bornAt[zombie] = now end
    elseif not bornAt[zombie] then
        bornAt[zombie] = now
    end
    Brain.thinkOne(zombie, d, phase, now)
    -- decided: one that stays is shown (fades in); one leaving the world stays hidden until it is gone, one
    -- that got no move this tick (urgentPush, againPush) until the next
    if hiddenAt[zombie] and not H.Hibernate.gone[zombie] and not urgentSet[zombie] and not againSet[zombie] then
        hiddenAt[zombie] = nil
    end
    seenX[zombie], seenY[zombie] = zombie:getX(), zombie:getY()
end

function Brain.thinkOne(zombie, d, phase, now)
    -- Asleep but we have no record: the flag is saved with the zombie and synced in MP, our data is not
    -- (loaded save, chunk reload, MP owner change), and the game reuses zombie objects without clearing
    -- it (new zombies at the edge of the loaded area arrive "asleep"). Indoors it keeps sleeping;
    -- outdoors it is handled like an awake zombie, so it goes looking for shelter.
    if zombie:isUseless() and not d.adopted and d.state ~= "sleep" and d.state ~= "homing" then
        d.adopted = true
        if indoors(zombie) then
            d.state, d.sleepReason, d.sleptAt = "sleep", "adopted: asleep indoors when loaded", now
            count("adopted asleep indoors")
            Zombies.checkSeat(zombie, d)
        else
            d.streetKey = dayKey()
            count("adopted asleep outdoors")
        end
        if H.Log.verbose() then
            H.trace("brain", "adopting a zombie loaded asleep " .. (indoors(zombie) and "indoors" or "outdoors") .. " | " .. H.describeDebug(zombie))
        end
    end
    -- Asleep indoors on a tile another zombie holds: one steps off, unseen (Zombies.unstack, test 71)
    if d.state == "sleep" and zombie:isUseless() and now >= (unstackAt[zombie] or 0) then
        local sq = zombie:getCurrentSquare()
        local list = sq and sq:getBuilding() and sq:getMovingObjects()
        if list and list:size() > 1 then
            unstackAt[zombie] = now + Brain.UNSTACK_RETRY_MS
            if Zombies.unstack(zombie) then
                count("asleep: stepped off a shared tile (found on one)")
            elseif not H.unwatched(sq) or driverNear(zombie) then
                -- in sight, or a car near: soon again (test 109: pairs stayed on for up to 30 s out of sight)
                unstackAt[zombie] = now + 5000
            elseif now < unstackMoveAt or not canPlace() then
                unstackAt[zombie] = now + 1000
            else
                -- no free tile in this room (test 107: 8 sleepers in a 14-tile room, one pair shared a tile for
                -- half an hour): another room. Never packed, it would share a tile again.
                unstackMoveAt = now + Brain.UNSTACK_MOVE_EVERY_MS
                if Zombies.placeInNest(zombie, "shared a tile, its room is full", H.unwatched, false) then
                    count("asleep: shared a tile in a full room, to another room")
                else
                    unstackAt[zombie] = now + Brain.UNSTACK_MOVE_RETRY_MS
                    count("asleep: shares a tile, no free room near")
                end
            end
        end
    end
    if d.badSeat and (d.state == "sleep") and fixSeat(zombie, d, now) then return end
    -- Our sleeper, but the flag is off and we did not do it (standUpFirst clears it on purpose): another
    -- mod cleared it (Project A-Life: a zombie that notices an NPC is woken to attack it). Without this it
    -- stayed "sleep" in our data, awake, and never went back to a nest that day. If it chases or walks
    -- somewhere, it is handled like a stage 2 wake: awake WOKEN_MS and while it chases, then back to a nest.
    -- Only a zombie that goes after something is woken. One that just stands there sleeps on: Bandits clears
    -- the flag of every ordinary zombie on each update (test 23: 2199 sleepers "woken" in 10 minutes, the
    -- streets filled up by morning; Compat/Bandits puts it back at once, this catches what slips through).
    -- Walking or thumping without a target is a sleeper that heard a sound (the game lets a useless zombie
    -- hear, see the guard below): test 25 woke 84 of them "outside" (path=sound), Bandits had cleared the
    -- flag in the same frame. They are put back to sleep and stopped, as the guard below does.
    if (d.state == "sleep" or d.waitAsleep) and not zombie:isUseless() and not d.standUntil then
        local st = tostring(zombie:getCurrentStateName())
        if zombie:getTarget() or string.find(st, "Lunge") or string.find(st, "Attack") then
            count("woken outside Hivelight (another mod)")
            H.debug("brain", "asleep in our data but awake and after someone (" .. st .. "): woken outside Hivelight | " .. H.describeDebug(zombie))
            Zombies.wake(zombie, "woken outside Hivelight (another mod)", "outside")
        else
            zombie:setUseless(true)
            count("asleep: flag cleared by another mod, set again")
        end
    end
    -- Asleep, but the game still lets a useless zombie hear: test 14 had sleepers walking to sounds and
    -- thumping windows and doors ("state sleep, useless=true, ThumpState, path=sound"). Waking up is ours
    -- to decide (Wake.lua): stop it where it is.
    -- By state only: the path goal flags stay set after pfb:cancel() (test 15: 0.5.4 checked them, "stopped"
    -- the same idle or sitting zombie ~2000 times, 655 000 log lines, 117 MB).
    if d.state == "sleep" and zombie:isUseless() then
        local st = tostring(zombie:getCurrentStateName())
        if string.find(st, "Thump") or string.find(st, "WalkToward") or string.find(st, "PathFind") then
            d.movedAsleep = (d.movedAsleep or 0) + 1
            count("asleep but moving (the game made it hear something), stopped")
            if d.movedAsleep == 1 or d.movedAsleep % 20 == 0 then
                H.debug("brain", "asleep but moving (" .. st .. ", time " .. d.movedAsleep .. "), stopped | " .. H.describeDebug(zombie))
            end
            Zombies.stopMoving(zombie)
        end
    end
    -- Stood up to be moved (standUpFirst), but a player came into sight first: awake on the street, it
    -- walked to a nest in front of the player or went for them (test 32). Asleep again, standing, until
    -- unseen; one that already has a target goes on.
    if d.standUntil and (phase == Phase.DAY or phase == Phase.DAWN) and not zombie:isUseless()
        and not zombie:getTarget() and not inGrace(now) and not H.unwatched(zombie:getCurrentSquare()) then
        d.standUntil = nil
        zombie:setUseless(true)
        Zombies.stopMoving(zombie)
        count("stood up to be moved, came into sight: asleep again")
    end
    if phase == Phase.DAY or phase == Phase.DAWN then
        toNest(zombie, d, phase, now)
    else
        toStreet(zombie, d, phase, now)
    end
end

-- Sandbox "Enable day/night cycle" turned off: wake the sleepers we meet, so they act vanilla again.
-- The sleep flag (useless) is saved with the zombie, so without this they would keep sleeping in old
-- saves. Same rule as adopting sleepers from a save: any useless zombie no other mod filtered out.
local function releaseSlice(list, n)
    local slice = math.min(n, math.max(Brain.SLICE_MIN, math.ceil(n / Brain.SLICE_ROUND_TICKS)))
    for _ = 1, slice do
        if Brain.cursor >= n then Brain.cursor = 0 end
        local zombie = list:get(Brain.cursor)
        Brain.cursor = Brain.cursor + 1
        if (zombie:isUseless() or Zombies.homing[zombie]) and Zombies.isOwnedHere(zombie) and Brain.isManaged(zombie) then
            Zombies.release(zombie, "Hivelight turned off in sandbox options")
            count("woken: Hivelight turned off")
        elseif Zombies.isOwnedHere(zombie) then
            freeFakeDead(zombie)
        end
    end
end

-- Nearest first: at game start and when a player arrives somewhere, the slices go through the zombie list
-- in its own order, ~10 moves a tick, so placing everything takes seconds. Test 28: a zombie on the street
-- 18 tiles from the player saw them before its turn came and chased them (a chasing zombie is left alone).
-- So zombies near players are handled first, nearest first.
Brain.NEAR_FIRST_TILES = 50
local nearQueue, nearAt, nearN, nearWhy = nil, 1, 0, nil
local nearGraceDone, nearArrivals = false, setmetatable({}, { __mode = "k" })

local function buildNearQueue(list, why)
    local players = {}
    for _, p in ipairs(H.players()) do
        if p:getCurrentSquare() then players[#players + 1] = p end
    end
    if #players == 0 then return false end
    local r2 = Brain.NEAR_FIRST_TILES * Brain.NEAR_FIRST_TILES
    local items = {}
    for i = 0, list:size() - 1 do
        local z = list:get(i)
        local best = nil
        for _, p in ipairs(players) do
            local dx, dy = z:getX() - p:getX(), z:getY() - p:getY()
            local d2 = dx * dx + dy * dy
            if d2 <= r2 and (not best or d2 < best) then best = d2 end
        end
        if best then items[#items + 1] = { z = z, d2 = best } end
    end
    table.sort(items, function(a, b) return a.d2 < b.d2 end)
    nearQueue, nearAt, nearN, nearWhy = {}, 1, #items, why
    for i, it in ipairs(items) do nearQueue[i] = it.z end
    H.info("brain", string.format("nearest first (%s): %d zombies within %d tiles of players are handled before the rest",
        why, nearN, Brain.NEAR_FIRST_TILES))
    return true
end

-- Newcomers first: test 33, driving into the centre of Riverside, 650 zombies loaded in 10 s (961 -> 1606)
-- and the game slowed to 34 ticks a second. The slices went on through the list in its own order,
-- visiting sleepers already in their nests, while zombies loaded awake next to the road waited for their
-- turn: the car came into sight first, they saw it and chased it (66 to 178 at once, 41 never visited).
-- So every FRESH_SCAN_MS the list is scanned for zombies Brain has not looked at (or that are far from
-- where it saw them: a reused object) within FRESH_TILES of a player, and they go first, nearest first.
Brain.FRESH_TILES = 90
Brain.FRESH_SCAN_MS = 300
Brain.FRESH_MOVED_TILES = 20
-- at most this many per scan, the nearest: test 34 had batches of 385-457 taking seconds while the car
-- moved on, and nearer newcomers waited for the batch to end
Brain.FRESH_BATCH = 100
local freshQueue, freshAt, freshN, freshScanAt = nil, 1, 0, 0

-- Born: zombies the game just made real (OnZombieCreate: the population manager loading them near a
-- player, a reused object included). The game sets the position after the event, so they are handled
-- from the next tick on, before anything else. Test 41: at 99 km/h zombies loaded 10 tiles from the car
-- and waited up to FRESH_SCAN_MS for the scan, then for their turn in a batch of hundreds.
-- Waiting newcomers are kept in buckets by distance to the nearest player (BORN_BUCKET_TILES wide), each
-- read from its head: nearest first with no sorting. Test 51 (Louisville checkpoint, 2700 zombies loaded):
-- the whole queue was sorted again every tick, the sort took the tick's budget, one zombie a tick was
-- handled, the queue grew and the sort took longer: up to 3.7 s a tick, 2-10 frames a second.
-- Distances are taken once, when a newcomer joins (at most BORN_INTAKE a tick).
Brain.BORN_BUCKET_TILES = 2
Brain.BORN_BUCKETS = 50         -- the last one takes everything farther (100 tiles and more)
Brain.BORN_INTAKE = 300
-- bornLast: the last index in use. Not #q: with the head taken out it counts from the front and gives a place
-- before the head (0.9.3 and before), the newcomer put there was skipped and waited for the regular round.
local bornQ, bornHead, bornLast = {}, {}, {}
local bornPending, bornMin = 0, 1
for b = 1, Brain.BORN_BUCKETS do bornQ[b], bornHead[b], bornLast[b] = {}, 1, 0 end
local function bornClear()
    for b = 1, Brain.BORN_BUCKETS do bornQ[b], bornHead[b], bornLast[b] = {}, 1, 0 end
    bornPending, bornMin = 0, 1
    againSet = setmetatable({}, { __mode = "k" })
end
local function bornIntake()
    local n = #born
    if n == 0 then return end
    local take = math.min(n, Brain.BORN_INTAKE)
    local w, nb = Brain.BORN_BUCKET_TILES, Brain.BORN_BUCKETS
    for i = 1, take do
        local z = born[i]
        local dist = H.nearestPlayerDist(z:getX(), z:getY())
        local b = math.min(nb, math.floor(dist / w) + 1)
        bornLast[b] = bornLast[b] + 1
        bornQ[b][bornLast[b]] = z
        if b < bornMin then bornMin = b end
    end
    bornPending = bornPending + take
    if take == n then
        born = {}
    else
        local rest = {}
        for i = take + 1, n do rest[#rest + 1] = born[i] end
        born = rest
    end
end
-- the nearest waiting newcomer, or nil
local function bornNext()
    while bornMin <= Brain.BORN_BUCKETS do
        local q, h = bornQ[bornMin], bornHead[bornMin]
        local z = q[h]
        if z then
            q[h] = nil
            bornHead[bornMin] = h + 1
            bornPending = bornPending - 1
            againSet[z] = nil
            return z
        end
        bornQ[bornMin], bornHead[bornMin], bornLast[bornMin] = {}, 1, 0
        bornMin = bornMin + 1
    end
    bornPending = 0
    return nil
end
function Brain.newcomersWaiting() return bornPending + #born end

local function onZombieCreate(zombie)
    if not zombie then return end
    -- a reused object: the game clears its modData (our record), not what we keep by the object
    H.Hibernate.gone[zombie] = nil
    Zombies.forget(zombie)
    seenX[zombie], seenY[zombie] = nil, nil
    againSet[zombie] = nil
    bornAt[zombie] = getTimestampMs()
    born[#born + 1] = zombie
    if not isServer() then
        local phase = State.get()
        if phase == Phase.DAY or phase == Phase.DAWN then
            hiddenAt[zombie] = bornAt[zombie]
            count("hidden when created until Brain decides")
        end
    end
end

local function scanFresh(list, now, phase)
    if freshQueue and freshAt <= freshN then return end    -- the last batch is not done yet
    -- in a burst the next batch is taken as soon as one is done
    if now - freshScanAt < Brain.FRESH_SCAN_MS and not Brain.burst then return end
    freshScanAt = now
    local px, py = {}, {}
    for _, p in ipairs(H.players()) do
        if p:getCurrentSquare() then px[#px + 1], py[#py + 1] = p:getX(), p:getY() end
    end
    if #px == 0 then return end
    local r2, moved2 = Brain.FRESH_TILES * Brain.FRESH_TILES, Brain.FRESH_MOVED_TILES * Brain.FRESH_MOVED_TILES
    local items = nil
    for i = 0, list:size() - 1 do
        local z = list:get(i)
        local x, y = z:getX(), z:getY()
        local sx = seenX[z]
        local fresh = sx == nil
        if not fresh then
            local dx, dy = x - sx, y - seenY[z]
            fresh = dx * dx + dy * dy > moved2
        end
        if fresh then
            local best = nil
            for k = 1, #px do
                local dx, dy = x - px[k], y - py[k]
                local d2 = dx * dx + dy * dy
                if d2 <= r2 and (not best or d2 < best) then best = d2 end
            end
            if best then
                items = items or {}
                items[#items + 1] = { z = z, d2 = best }
            end
        end
    end
    Brain.burstBacklog = (items and #items or 0) + Brain.newcomersWaiting()
    local burst = Brain.burstBacklog >= Brain.BURST_MIN and (phase == Phase.DAY or phase == Phase.DAWN)
    if burst ~= Brain.burst then
        Brain.burst = burst
        H.debug("brain", burst and string.format("burst on: %d newcomers near players, %d+ ms and %d moves a tick",
            Brain.burstBacklog, Brain.BURST_BUDGET_MS, Brain.BURST_PLACES) or "burst off")
    end
    if not items then return end
    -- the nearest FRESH_BATCH, by 1-tile buckets (a sort of 2000 items with a Lua comparison took tens of ms)
    local buckets, nearest = {}, math.huge
    for i = 1, #items do
        local d = math.sqrt(items[i].d2)
        if d < nearest then nearest = d end
        local b = math.floor(d) + 1
        local q = buckets[b]
        if not q then q = {} buckets[b] = q end
        q[#q + 1] = items[i].z
    end
    freshQueue, freshAt, freshN = {}, 1, 0
    local limit = math.min(#items, Brain.FRESH_BATCH)
    for b = 1, Brain.FRESH_TILES + 1 do
        local q = buckets[b]
        if q then
            for i = 1, #q do
                if freshN >= limit then break end
                freshN = freshN + 1
                freshQueue[freshN] = q[i]
            end
            if freshN >= limit then break end
        end
    end
    if #items >= 50 then
        H.debug("brain", string.format("newcomers first: %d zombies Brain has not seen yet within %d tiles of players, nearest %.0f tiles, the nearest %d now",
            #items, Brain.FRESH_TILES, nearest, freshN))
    end
end

-- Runs queue entries from at to n, at most max of them and within the tick's budget; returns the new at
-- and how many were run
local function runQueue(queue, at, n, max, phase, start, counter)
    local k = 0
    while at <= n and k < max do
        local zombie = queue[at]
        queue[at] = nil
        at, k = at + 1, k + 1
        if not zombie:isDead() and Zombies.isOwnedHere(zombie) and Brain.isManaged(zombie) then
            if counter then count(counter) end
            H.try("Brain.think", Brain.think, zombie, phase)
        else
            -- not ours (a bandit, another owner): seen, or it would be queued again at every scan
            seenX[zombie], seenY[zombie] = zombie:getX(), zombie:getY()
        end
        if getTimestampMs() - start >= Brain.budgetMs then break end
    end
    return at, k
end

-- the urgent ones (see urgentPush) before anything else; those the budget leaves wait for the next tick
local function runUrgent(phase, start)
    if #urgent == 0 then return end
    local list = urgent
    urgent = {}
    Brain.freshNow = true
    for i = 1, #list do
        local z = list[i]
        urgentSet[z] = nil
        if not z:isDead() and z:getCurrentSquare() then
            if getTimestampMs() - start >= Brain.budgetMs then
                urgentPush(z)
            elseif Zombies.isOwnedHere(z) and Brain.isManaged(z) then
                count("handled first: in sight, no move left last tick")
                H.try("Brain.think", Brain.think, z, phase)
            end
        end
    end
    Brain.freshNow = false
end

local function nearFirst(list, phase, start)
    if phase == Phase.DAY or phase == Phase.DAWN then
        runUrgent(phase, start)
        if getTimestampMs() - start >= Brain.budgetMs then return end
    elseif #urgent > 0 then
        urgent, urgentSet = {}, setmetatable({}, { __mode = "k" })
    end
    -- many at once: nearest to a player first (test 46: 1534 in 10 s on the road into Louisville, in the
    -- order the game made them; those in view of the car waited behind those far away)
    if Brain.newcomersWaiting() > 0 and (phase == Phase.DAY or phase == Phase.DAWN) then
        bornIntake()
        Brain.freshNow = true
        local k, max = 0, Brain.placesMax - 1
        while k < max do
            local zombie = bornNext()
            if not zombie then break end
            k = k + 1
            -- one unloaded meanwhile (no square) is left to the regular slice when it comes back
            if not zombie:isDead() and zombie:getCurrentSquare() and Zombies.isOwnedHere(zombie)
                and Brain.isManaged(zombie) then
                count("handled when created")
                H.try("Brain.think", Brain.think, zombie, phase)
            else
                seenX[zombie], seenY[zombie] = zombie:getX(), zombie:getY()
            end
            if getTimestampMs() - start >= Brain.budgetMs then break end
        end
        Brain.freshNow = false
        if getTimestampMs() - start >= Brain.budgetMs then return end
    elseif Brain.newcomersWaiting() > 0 then
        born = {}       -- at night the regular slices are enough
        bornClear()
    end
    scanFresh(list, start, phase)
    -- fewer than PLACES_PER_TICK: each of these may take a move, the regular slice keeps one
    local k = 0
    if freshQueue then
        Brain.freshNow = true
        freshAt, k = runQueue(freshQueue, freshAt, freshN, Brain.placesMax - 1, phase, start, "newcomers handled first")
        Brain.freshNow = false
        if freshAt > freshN then freshQueue = nil end
        if getTimestampMs() - start >= Brain.budgetMs then return end
    end
    if not nearGraceDone and inGrace(start) then
        nearGraceDone = buildNearQueue(list, "game start")
    end
    for p, untilMs in pairs(H.arriving) do
        if nearArrivals[p] ~= untilMs then
            nearArrivals[p] = untilMs
            buildNearQueue(list, "arrival of " .. tostring(p:getUsername()))
        end
    end
    if not nearQueue then return end
    nearAt = runQueue(nearQueue, nearAt, nearN, Brain.placesMax - 1 - k, phase, start)
    if nearAt > nearN then
        H.debug("brain", "nearest first (" .. tostring(nearWhy) .. "): done")
        nearQueue = nil
    end
end

local function onTick()
    keepHidden(getTimestampMs())     -- (no next() in Kahlua: test 69, every tick failed)
    if Brain.paused then return end
    local start = getTimestampMs()
    if not Config.get("Enabled") then
        local cell = getCell()
        local list = cell and cell:getZombieList()
        if list and list:size() > 0 then releaseSlice(list, list:size()) end
        H.Hibernate.tick(start, "Hivelight turned off in sandbox options")
        return
    end
    if not Brain.startedAt and not isGamePaused() then Brain.startedAt = start end
    local cell = getCell()
    if not cell then return end
    local list = cell:getZombieList()
    local n = list:size()
    Brain.population = n
    -- players' homes are noted all the time, not only when a zombie is placed (Nests.isPlayerHome)
    if start - (Brain.homesAt or 0) >= 1000 then
        Brain.homesAt = start
        H.Nests.notePlayerHomes()
    end
    -- at night hibernated zombies come back, also where no zombie is loaded yet
    H.Hibernate.tick(start)
    -- by day cleared buildings get zombies from the reserve back (Refill.lua)
    H.Refill.tick(start)
    Brain.placesThisTick = 0
    Brain.tickStart = start
    -- a crowd just created bursts at once, without waiting for the next scan
    local phase = State.get()
    local waiting = Brain.newcomersWaiting()
    if waiting > (Brain.waitingPeak or 0) then Brain.waitingPeak = waiting end
    local burst = Brain.burst or (waiting >= Brain.BURST_MIN and (phase == Phase.DAY or phase == Phase.DAWN))
    local backlog = math.max(Brain.burstBacklog, waiting)
    Brain.budgetMs = burst and math.min(Brain.BURST_MAX_MS,
        math.max(Brain.BURST_BUDGET_MS, 4 + backlog / Brain.BURST_MS_PER)) or Brain.BUDGET_MS
    Brain.placesMax = burst and Brain.BURST_PLACES or Brain.PLACES_PER_TICK
    if burst then count("ticks in a burst (newcomers)") end
    Brain.phaseTicks = (Brain.phaseTicks or 0) + 1
    if n == 0 then return end

    nearFirst(list, phase, start)
    local slice = 0
    if start >= Brain.sliceAt then
        -- from the planned time, not from now: at 75 fps it would otherwise run every second frame
        Brain.sliceAt = math.max(Brain.sliceAt + Brain.SLICE_MS, start)
        slice = math.min(n, math.max(Brain.SLICE_MIN, math.ceil(n / Brain.SLICE_ROUND_TICKS)))
    end
    for i = 1, slice do
        if Brain.cursor >= n then Brain.cursor = 0 end
        local zombie = list:get(Brain.cursor)
        Brain.cursor = Brain.cursor + 1
        if Zombies.isOwnedHere(zombie) then
            if Brain.isManaged(zombie) then H.try("Brain.think", Brain.think, zombie, phase)
            else freeFakeDead(zombie) end
        end
        -- the regular slice keeps the normal budget: a burst is for newcomers only
        if getTimestampMs() - start >= Brain.BUDGET_MS then
            count("ticks over the time budget")
            break
        end
    end
    H.Hibernate.flush()
end

-- A local player moved far in an instant (teleport, a spawn chooser, a debug teleport): the area around
-- them loads in with its zombies on the street, and in their sight none of them would be moved (test:
-- Spawn Selector keeps the game paused on its map, the start grace was over by the time the player
-- arrived). H.arrive lets instant moves ignore that player for a while.
Brain.TELEPORT_TILES = 60
local lastPos, lastPosAt = {}, 0
local function checkArrivals()
    local now = getTimestampMs()
    if now - lastPosAt < 500 then return end
    lastPosAt = now
    if isServer() then return end
    local list = IsoPlayer.getPlayers()
    if not list then return end
    for i = 0, list:size() - 1 do
        local p = list:get(i)
        if p and not p:isDead() then
            local key = p:getPlayerNum()
            local old = lastPos[key]
            local x, y = p:getX(), p:getY()
            if old then
                local jump = math.sqrt((x - old.x) ^ 2 + (y - old.y) ^ 2)
                if jump > Brain.TELEPORT_TILES then
                    H.arrive(p, string.format("moved %.0f tiles at once", jump))
                end
            end
            lastPos[key] = { x = x, y = y }
        end
    end
end
Events.OnTick.Add(H.Perf.wrap("arrivals", checkArrivals))

local function statsText(t)
    local parts = {}
    for k, v in pairs(t) do parts[#parts + 1] = k .. " " .. v end
    table.sort(parts)
    return #parts > 0 and table.concat(parts, ", ") or "none"
end

-- Called by the Watch summary: decisions since the last call, then reset.
function Brain.takeStats()
    local peak = Brain.waitingPeak or 0
    Brain.waitingPeak = 0
    if peak > 0 then Brain.stats["newcomers waiting (most at once)"] = peak end
    local text = statsText(Brain.stats)
    Brain.stats = {}
    return text
end

-- Called by Story at a phase change: decisions during the phase, then reset.
-- Returns the stats table, its text and the number of Brain ticks during the phase.
function Brain.takePhaseStats()
    local t, ticks = Brain.phaseStats, Brain.phaseTicks or 0
    Brain.phaseStats, Brain.phaseTicks = {}, 0
    return t, statsText(t), ticks
end

function Brain.setPaused(paused, why)
    if Brain.paused == paused then return end
    Brain.paused = paused
    H.info("brain", (paused and "automation PAUSED" or "automation resumed") .. " (" .. tostring(why) .. ")")
end

Bus.on("PhaseChanged", function(phase, old)
    H.info("brain", "phase " .. tostring(old) .. " -> " .. phase .. (Brain.paused and " (automation paused)" or ""))
end, "Hivelight")

Events.OnTick.Add(H.Perf.wrap("brain", onTick))
if Events.OnZombieCreate then Events.OnZombieCreate.Add(onZombieCreate) end

return Brain
