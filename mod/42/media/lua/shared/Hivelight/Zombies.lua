-- Low-level zombie operations: who decides for a zombie, sleep, wake, walk to a nest.
-- See docs/RESEARCH.md: sleep = setUseless(true), which the game syncs to every client.
-- Every operation is logged (category "zombie" / "homing") with the zombie's full state.

require "Hivelight/Core"
require "Hivelight/Config"
require "Hivelight/Bus"
require "Hivelight/Net"
require "Hivelight/Nests"
local H = Hivelight
local Bus, Config = H.Bus, H.Config

local Zombies = {
    homing = {},            -- zombie -> walk state, see Zombies.walkPlan
    -- No fixed time per walk: zombies were sent 30..70 tiles and a slow one makes ~0.5 tile/s, so a
    -- 2-minute limit ran out on the way (test 7). A walk fails when it stops getting closer instead.
    NO_PROGRESS_MS = 60000,     -- a leg fails when the zombie got no tile closer to its point for this long
    ROOM_LEG_MS = 25000,        -- the same for the last leg, already inside the building
    ENTRANCE_NEAR = 3,          -- tiles: a walk that failed further from its entrance does not blame the entrance
    BREAK_TIMEOUT_MS = 180000,  -- the same on a sound leg (thumping a door down is slow)
    -- Thumping a barricade in sight counts as progress this long: a plank has 1000 health, a metal sheet 5000,
    -- a blow takes 1 to 5. With the limits above a lone zombie left every barricade half broken.
    BARRICADE_MS = 3600000,
    MAX_TRIP_MS = 480000,       -- hard limit for a whole walk, whatever happens (but see BARRICADE_MS)
    ARRIVE_DIST = 1.5,
    CHECK_MS = 1000,
    STUCK_SECONDS = 5,      -- no movement this long while walking = path failed
    MAX_RETRIES = 2,        -- re-issue the path this many times per leg
    MAX_REPLANS = 2,        -- pick another building this many times
    MAX_REISSUES = 3,       -- say it again this many times per leg when the zombie stands idle with its order
    MAX_CLIMBS = 6,         -- stop it and tell it to climb this many times, then leave it to the game's path
    MAX_HIJACKS = 8,        -- give the path back this many times when wandering replaces it
    GETUP_MS = 4000,
    -- a sitting zombie needs GETUP_MS to stand up before it can walk
    MIN_PROGRESS = 1.0,     -- a walk that failed after moving less than this: the zombie, not the way, is the problem
    UNSEEN_FINISH_S = 3,    -- a walking zombie out of sight this many checks in a row finishes its walk instantly
    WOKEN_MS = 90000,       -- a zombie woken by noise/attack/a player stays awake at least this long
    THUMP_GIVEUP_MS = 8000, -- thumping this long on a leg that may not break: stop (test 18: inner doors, 60 s)
}
H.Zombies = Zombies

local MD_KEY = "Hivelight"

-- Local, unsynced per-zombie data. Lost on chunk unload and on owner change in MP.
function Zombies.data(zombie)
    local md = zombie:getModData()
    local d = md[MD_KEY]
    if not d then
        -- jitter: where in a dusk/dawn transition this zombie reacts (0..1), so they do not all move at once
        d = { state = "awake", jitter = ZombRand(1000) / 1000 }
        md[MD_KEY] = d
    end
    return d
end

-- Who decides for this zombie: SP: this Lua state; MP client: the owner; MP server: nobody
-- (the owner's packets would overwrite any change the server makes).
function Zombies.isOwnedHere(zombie)
    if isClient() then return not zombie:isRemoteZombie() end
    if isServer() then return false end
    return true
end

function Zombies.findByOnlineID(id)
    local cell = getCell()
    if not cell then return nil end
    local list = cell:getZombieList()
    for i = 0, list:size() - 1 do
        local z = list:get(i)
        if z:getOnlineID() == id then return z end
    end
    return nil
end

function Zombies.isAsleep(zombie) return zombie:isUseless() end

-- Zombies sitting against a wall ignore pathToLocation (police station test: they kept sitting, and
-- every failed walk marked the door they were sent to as blocked). They stand up when "alerted".
function Zombies.isSitting(zombie)
    if zombie:isSitAgainstWall() then return true end
    local st = zombie:getCurrentStateName()
    return st ~= nil and string.find(tostring(st), "Sitting") ~= nil
end

-- In the middle of something that must not be cut short: thumping, climbing, lunging, falling, getting up.
-- Burning (put to sleep in a house it sets the house on fire, moved it carries the fire), held by a player
-- or holding someone (B42 grapple). The grapple methods are checked once: older builds may lack them.
local grapple = nil
local function heldOrBurning(zombie)
    if zombie:isOnFire() then return true end
    if grapple == nil then
        grapple = pcall(function() return zombie:isBeingGrappled() or zombie:isGrappling() end)
    end
    return grapple and (zombie:isBeingGrappled() or zombie:isGrappling())
end

function Zombies.isBusy(zombie)
    if heldOrBurning(zombie) then return true end
    local st = tostring(zombie:getCurrentStateName())
    -- not Thump: a thump lasts until the door breaks (test 13: zombie#496, back from the night, thumped an
    -- inner door of the police station all morning and was never put to sleep); sleep stops it (stopMoving)
    return string.find(st, "Climb") or string.find(st, "Lunge") or string.find(st, "Attack")
        or string.find(st, "Fall") or string.find(st, "GetUp") or string.find(st, "Stagger") or string.find(st, "OnGround")
        or string.find(st, "HitReaction") or string.find(st, "Smash") or string.find(st, "ForceOpen")
        -- rising from a corpse, thrown by a player, hit by a car, bumped, walked into a wall, going down to crawl
        or string.find(st, "Reanimate") or string.find(st, "Grappled") or string.find(st, "VehicleCollision")
        or string.find(st, "Bumped") or string.find(st, "CollideWithWall") or string.find(st, "GetDown")
end

-- Stop whatever the zombie is doing: path, walk, thump. setUseless does not: test 12 zombie#688 was
-- put in a nest while walking (WalkTowardState keeps its own target), walked on "asleep" to a door and
-- thumped it; the thumps woke the zombies sleeping around it, which went to the noise and broke more.
function Zombies.stopMoving(zombie)
    local pfb = zombie:getPathFindBehavior2()
    if pfb then pfb:cancel() end
    zombie:setPath2(nil)
    zombie:setThumpTarget(nil)
    local st = tostring(zombie:getCurrentStateName())
    if string.find(st, "WalkToward") or string.find(st, "PathFind") or string.find(st, "Thump")
        or string.find(st, "Lunge") or string.find(st, "TurnAlerted") then
        zombie:changeState(ZombieIdleState.instance())
    end
end

function Zombies.isIndoors(zombie)
    local sq = zombie:getCurrentSquare()
    return sq ~= nil and sq:getBuilding() ~= nil
end

local function watch(zombie, why) if H.Watch then H.Watch.add(zombie, why) end end

-- Story: what happened to one zombie during one walk, written as a single [story] line when the walk
-- ends (asleep, released, gave up, distracted, unloaded). Kept outside modData (not saved), weak keys.
local stories = setmetatable({}, { __mode = "k" })
local function clock()
    local gt = getGameTime()
    return gt and string.format("%02d:%02d", gt:getHour(), gt:getMinutes()) or "--:--"
end
function Zombies.story(zombie, text)
    local st = stories[zombie]
    if not st then
        st = { started = getTimestampMs(), lines = {} }
        stories[zombie] = st
    end
    if #st.lines < 24 then st.lines[#st.lines + 1] = clock() .. " " .. text
    elseif #st.lines == 24 then st.lines[25] = "..." end
end
function Zombies.storyEnd(zombie, outcome)
    local st = stories[zombie]
    if not st then return end
    stories[zombie] = nil
    if H.Brain then H.Brain.count("walk ended: " .. (outcome:match("^ASLEEP %S+") or outcome:match("^%S+"))) end
    H.debug("story", H.zid(zombie) .. string.format(" (%.0f s): ", (getTimestampMs() - st.started) / 1000)
        .. table.concat(st.lines, " > ") .. " >> " .. outcome)
end

-- Sleeping pose (sandbox SitToSleep, % of sleepers): sit against a wall like the zombies the game itself
-- seats. Only indoors, on a square with a wall (or, unseen, one step away from one in the same room),
-- facing away from it. The game's ZombiePopulationManager.sitAgainstWall is not reachable from Lua; this
-- is what it does: wall type bits 1 N, 2 S, 4 W, 8 E wall -> face S, N, E, W (two walls: diagonal).
local function hasBit(v, b) return math.floor(v / b) % 2 == 1 end
local function facingFor(sq)
    local wt = sq and sq:getWallType() or 0
    if wt <= 0 then return nil end
    for _, c in ipairs({ { 1, 4, "SE" }, { 1, 8, "SW" }, { 2, 4, "NE" }, { 2, 8, "NW" } }) do
        if hasBit(wt, c[1]) and hasBit(wt, c[2]) then return c[3] end
    end
    for _, c in ipairs({ { 1, "S" }, { 2, "N" }, { 4, "E" }, { 8, "W" } }) do
        if hasBit(wt, c[1]) then return c[2] end
    end
    return nil
end

-- Puts the zombie in the middle of square n (as the game seats them: ZombiePopulationManager.sitAgainstWall).
local function putOn(zombie, n)
    zombie:setX(n:getX() + 0.5)
    zombie:setY(n:getY() + 0.5)
    zombie:setLastX(n:getX() + 0.5)
    zombie:setLastY(n:getY() + 0.5)
    zombie:setCurrent(n)
    zombie:setMovingSquareNow()
end

-- Faces away from the wall. The game also turns the model at once (AnimationPlayer, not exposed to Lua;
-- IsoGameCharacter.setTargetAndCurrentDirection does the same): without
-- it the model turned while sitting down and could slide off the wall (test 71: 23 of 715 sitters moved
-- 0.3-1.3 tiles, one onto a neighbour's tile).
local snapWarned = false
local function seat(zombie, face)
    local dir = IsoDirections[face]
    zombie:setDir(dir)
    zombie:setForwardDirection(dir:ToVector())
    local ok, err = pcall(function()
        zombie:setTargetAndCurrentDirection(zombie:getForwardDirectionX(), zombie:getForwardDirectionY())
    end)
    if not ok and not snapWarned then
        snapWarned = true
        H.warn("pose", "turning the model at once failed (sitters may turn while sitting down): " .. tostring(err))
    end
end

-- An empty square with a wall in the same room within r steps (r = 1: not across a wall or a door).
local function wallSquareNear(sq, r)
    local room = sq:getRoom()
    local cell = getCell()
    for k = 1, r do
        for dx = -k, k do
            for dy = -k, k do
                if math.abs(dx) == k or math.abs(dy) == k then
                    local n = cell:getGridSquare(sq:getX() + dx, sq:getY() + dy, sq:getZ())
                    if n and n:getRoom() == room and H.emptySquare(n) and facingFor(n) and not H.openSky(n)
                        and (k > 1 or not sq:isBlockedTo(n)) then
                        return n
                    end
                end
            end
        end
    end
    return nil
end

local function sitDown(zombie, d)
    -- Already sitting: standUpFirst moves some sitters as they are (just loaded, a car near), and they
    -- landed on any free square of the room (test 71: 210 "already sitting", the player saw sitters in the
    -- middle of rooms). Unseen, such a one goes to a wall square near (up to 4 steps) and faces away from it.
    local already = Zombies.isSitting(zombie)
    if not already then
        if zombie:isCrawling() then return nil end      -- a crawler has no sitting pose (sandbox: crawlers)
        local percent = Config.get("SitToSleep") or 0
        if percent <= 0 then return nil end
        if d.sitRoll == nil then d.sitRoll = ZombRand(100) end
        if d.sitRoll >= percent then return nil end
    end
    local sq = zombie:getCurrentSquare()
    if not sq or not sq:getBuilding() then return already and "already sitting" or nil end
    local face = facingFor(sq)
    -- another zombie on this tile (test 15: two zombies sitting on one tile)
    local crowded = not H.emptySquare(sq, zombie)
    local unseen = H.unwatched(sq)
    if (not face or crowded) and unseen then
        local n = wallSquareNear(sq, already and 4 or 1)
        if n then
            putOn(zombie, n)
            sq, face, crowded = n, facingFor(n), false
        end
    end
    if already then
        d.badSeat = not face or crowded or nil       -- Brain gets it up (Zombies.reseat)
        if face and not crowded then
            if unseen then
                putOn(zombie, sq)
                seat(zombie, face)
            end
            return "already sitting, at the wall, facing " .. face
        end
        return "already sitting, NOT at a wall (" .. (crowded and "shared tile" or "no wall")
            .. (unseen and ", no free wall square within 4" or ", in sight") .. ")"
    end
    if crowded then return nil end      -- stands: a sitting pair on one tile looks worse
    if not face then return nil end
    -- like the game's own seating (ZombiePopulationManager.sitAgainstWall): the middle of the square (only
    -- unseen: in sight it would be a jump), the flag (it is the animation variable "issitting") and the
    -- direction. 0.5.3 also called changeState(ZombieSittingState): its enter() sets onFloor, the game then
    -- took the zombie for one lying on the floor (test 14: they lay instead of sitting, and
    -- ZombieOnGroundState cleared the flag).
    if unseen then putOn(zombie, sq) end
    seat(zombie, face)
    zombie:setSitAgainstWall(true)
    Zombies.poseChecks[zombie] = getTimestampMs() + 3000
    return "sat down against the wall, facing " .. face
end

-- Falling asleep on a tile another zombie stands on: one step to an empty square of the same room (or
-- of the street, outdoors), if nobody sees it. Test 16: night roamers walk indoors in crowds that share
-- tiles, at dawn they slept where they stood ("arrived: already inside"), 37 asleep on shared tiles.
-- true if moved.
function Zombies.spreadOut(zombie)
    local sq = zombie:getCurrentSquare()
    if not sq or H.emptySquare(sq, zombie) or not H.unwatched(sq) then return false end
    local room, building = sq:getRoom(), sq:getBuilding()
    local cell = getCell()
    for r = 1, 2 do
        for dx = -r, r do
            for dy = -r, r do
                if math.abs(dx) == r or math.abs(dy) == r then
                    local n = cell:getGridSquare(sq:getX() + dx, sq:getY() + dy, sq:getZ())
                    if n and n:getRoom() == room and n:getBuilding() == building and H.emptySquare(n) and not H.openSky(n)
                        and (r > 1 or not sq:isBlockedTo(n)) then
                        putOn(zombie, n)
                        return true
                    end
                end
            end
        end
    end
    return false
end

-- In sight nobody is moved, so a zombie about to sleep on a tile where another sleeps walks to a free one of
-- the same room first. Test 109, the Muldraugh police station at dawn: 103 night roamers had walked in, fell
-- asleep where they stood in one second in front of the player, 24 of them on a tile with another.
Zombies.SPOT_TILES = 5
Zombies.SPOT_MAX = 3            -- this many tiles one after another, then it sleeps where it is
Zombies.SPOT_HOLD_MS = 6000     -- a tile somebody walks to is not offered to the next one
local heldTiles, heldSwept = {}, 0

local function sharesWithSleeper(zombie)
    local sq = zombie:getCurrentSquare()
    local list = sq and sq:getMovingObjects()
    if not list or list:size() < 2 then return false end
    for i = 0, list:size() - 1 do
        local o = list:get(i)
        if o ~= zombie and instanceof(o, "IsoZombie") and o:isUseless() and not o:isDead() then return true end
    end
    return false
end

-- a leg (Nests.planFor) to that free tile, nil if it may sleep where it is or there is none
local function freeTileLeg(zombie)
    local sq = zombie:getCurrentSquare()
    if not sq or not sq:getBuilding() or not sharesWithSleeper(zombie) or H.unwatched(sq) then return nil end
    local now = getTimestampMs()
    if now - heldSwept >= 10000 then
        heldSwept = now
        local keep = {}
        for key, till in pairs(heldTiles) do if till > now then keep[key] = till end end
        heldTiles = keep
    end
    local room, building, cell = sq:getRoom(), sq:getBuilding(), getCell()
    for r = 1, Zombies.SPOT_TILES do
        for dx = -r, r do
            for dy = -r, r do
                if math.abs(dx) == r or math.abs(dy) == r then
                    local x, y, z = sq:getX() + dx, sq:getY() + dy, sq:getZ()
                    local key = x .. "," .. y .. "," .. z
                    local n = (heldTiles[key] or 0) <= now and cell:getGridSquare(x, y, z)
                    if n and n:getRoom() == room and n:getBuilding() == building and H.emptySquare(n) and not H.openSky(n)
                        and (r > 1 or not sq:isBlockedTo(n)) then
                        heldTiles[key] = now + Zombies.SPOT_HOLD_MS
                        return { x = x, y = y, z = z, label = "a free tile", inside = true, spot = true }
                    end
                end
            end
        end
    end
    return nil
end

-- A sleeper on a tile another zombie holds (test 71: 20 pairs by morning). Not from our placing: a
-- zombie saved asleep there comes back with its chunk a few ticks after the chunk loads, and by then
-- Nests could have put another one on the square that looked empty; some were saved stacked earlier.
-- Unseen: one step off, a sitter back to a wall. true if moved.
function Zombies.unstack(zombie)
    if not Zombies.spreadOut(zombie) then return false end
    if Zombies.isSitting(zombie) then pcall(sitDown, zombie, Zombies.data(zombie)) end
    return true
end

-- A sleeper sitting away from any wall, or on another's tile (sitDown: d.badSeat): a wall square near that
-- became free? true if it sits well now.
function Zombies.reseat(zombie, d)
    local ok = pcall(sitDown, zombie, d)
    return ok and not d.badSeat
end

-- Loaded asleep and sitting: nobody has looked where it sits yet (sitDown was not called for it).
function Zombies.checkSeat(zombie, d)
    if Zombies.isSitting(zombie) and not facingFor(zombie:getCurrentSquare()) then d.badSeat = true end
end

-- getting up because of a bad seat (Brain, fixSeat) is over, whatever happens to it now
local function seatDone(d)
    if d.seatUntil then d.standUntil = nil end
    d.seatUntil, d.badSeat = nil, nil
end

-- why: free text for logs. Stored as data.sleepReason (the self-test reads it).
function Zombies.sleep(zombie, why)
    local before = zombie:isUseless()
    Zombies.homing[zombie] = nil
    zombie:setUseless(true)
    -- drop what is left of its path: a zombie put to sleep with a path still walked it (test 9: it slept
    -- at the window, the path carried it back out to the street), and stop a walk or thump in progress
    Zombies.stopMoving(zombie)
    local d = Zombies.data(zombie)
    d.state, d.sleepReason, d.sleptAt = "sleep", tostring(why), getTimestampMs()
    d.waitAsleep = nil
    seatDone(d)
    -- the building it sleeps in (Refill: lured out by day and killed, it is that building's loss)
    local sq = zombie:getCurrentSquare()
    local b = sq and sq:getBuilding()
    local def = b and b:getDef()
    d.nest = def and H.Nests.buildingKey(def) or nil
    local spread = Zombies.spreadOut(zombie)
    if spread and H.Brain then H.Brain.count("asleep: stepped off a shared tile") end
    local ok, pose = pcall(sitDown, zombie, d)
    if not ok then H.warn("pose", "sitting down failed: " .. tostring(pose)) pose = nil end
    if pose and H.Brain then
        if not string.find(pose, "^already") then H.Brain.count("asleep sitting against a wall")
        elseif string.find(pose, "NOT at a wall") then H.Brain.count("asleep sitting, NOT at a wall")
        elseif string.find(pose, "at the wall") then H.Brain.count("asleep sitting, was sitting: at the wall") end
    end
    if H.Log.verbose() then
        H.debug("zombie", "sleep (" .. tostring(why) .. "): useless " .. tostring(before) .. " -> "
            .. tostring(zombie:isUseless()) .. (pose and (", " .. pose) or "") .. " | " .. H.describe(zombie))
    end
    Zombies.storyEnd(zombie, "ASLEEP " .. (Zombies.isIndoors(zombie) and "indoors" or "OUTDOORS") .. " (" .. tostring(why) .. ")")
    Bus.emit("ZombieSleep", zombie)
end

-- reason: "phase ..." or a stage 2 trigger ("noise", "attacked", "player", "nest-mate"); triggers keep
-- the zombie awake for WOKEN_MS (Brain leaves it alone, Watch counts it as legitimately awake).
function Zombies.wake(zombie, reason, trigger)
    local wasAsleep = zombie:isUseless()
    if Zombies.homing[zombie] then Zombies.storyEnd(zombie, "woken: " .. tostring(reason)) end
    Zombies.homing[zombie] = nil
    zombie:setUseless(false)
    local d = Zombies.data(zombie)
    d.state, d.sleepReason = "awake", nil
    seatDone(d)
    d.placeTries, d.placeRetryAt, d.providedNest, d.waitAsleep = nil, nil, nil, nil
    if trigger then
        d.woken, d.wokenUntil = trigger, getTimestampMs() + Zombies.WOKEN_MS
        -- it was asleep: once it calms down in sight of a player it walks back to a nest (Brain), not
        -- "appeared awake in sight: asleep where it stands". Test 60: sleepers loaded with the chunk have no
        -- placeDone (our data does not survive an unload), woken by noise next to an invisible player they
        -- stood on the street for minutes, put to sleep standing, never unseen.
        d.placeDone = true
        -- a sitting zombie ignores paths: make it stand up (Wake then sends it to look at the noise)
        if Zombies.isSitting(zombie) then
            zombie:setTurnAlertedValues(math.floor(zombie:getX()) + 1, math.floor(zombie:getY()))
        end
    end
    H.debug("zombie", "wake (" .. tostring(reason) .. "): useless " .. tostring(wasAsleep) .. " -> "
        .. tostring(zombie:isUseless()) .. " | " .. H.describeDebug(zombie))
    if trigger then watch(zombie, "woken: " .. tostring(trigger)) end
    if wasAsleep then Bus.emit("ZombieWake", zombie, trigger or reason or "phase") end
end

-- Night: stop controlling the zombie, it behaves like a vanilla zombie until the next day.
function Zombies.release(zombie, why)
    Zombies.homing[zombie] = nil
    zombie:setUseless(false)
    local d = Zombies.data(zombie)
    d.state, d.sleepReason = "roam", nil
    seatDone(d)
    d.woken, d.wokenUntil, d.placeTries, d.placeRetryAt, d.providedNest = nil, nil, nil, nil, nil
    d.waitAsleep = nil
    if H.Log.verbose() then H.debug("zombie", "released to roam (" .. tostring(why) .. ") | " .. H.describe(zombie)) end
    Zombies.storyEnd(zombie, "ROAMING (" .. tostring(why) .. ")")
end

-- Walking ------------------------------------------------------------------------------------------

-- to the centre of the leg's tile (leg.x, leg.y is its corner: measuring to the corner made a zombie
-- standing outside a door count as "at the entrance", police station test)
local function distTo(zombie, p)
    return math.sqrt((zombie:getX() - p.x - 0.5) ^ 2 + (zombie:getY() - p.y - 0.5) ^ 2)
end

-- Standing right outside an open window: tell it to climb. A path does not do it (test 96): from the square in
-- front the way in is a straight line, the game then walks the zombie without a path (WalkTowardState), and
-- that state has no way over into climbing (media/actiongroups/zombie/walktoward): it ran on the spot.
-- true: handled. false: a door, a window still to be broken, not on that square: walk as usual.
local function climbIn(zombie, h, leg)
    local e = h.plan.entrance
    if not leg.entrance or not e or (h.climbs or 0) >= Zombies.MAX_CLIMBS or zombie:isCrawling()
        or math.floor(zombie:getX()) ~= e.ox or math.floor(zombie:getY()) ~= e.oy or math.floor(zombie:getZ()) ~= 0 then
        return false
    end
    local w, open = H.Nests.windowOf(e)
    if not w or not open and leg.sound then return false end
    if not open or not w:canClimbThrough(zombie) then
        -- closed since it was chosen, or furniture behind it: another entrance, no point in pushing at this one
        H.info("homing", H.zid(zombie) .. " cannot climb in at " .. e.x .. "," .. e.y .. (open and "" or " (not open any more)")
            .. " | " .. H.describe(zombie))
        Zombies.story(zombie, "cannot climb in here")
        if H.Brain then H.Brain.count("window cannot be climbed") end
        if open then H.Nests.noWayIn(h.plan.def, e) else H.Nests.markBlocked(h.plan.def, e) end
        h.exclude[e.x .. "," .. e.y] = true
        Zombies.apply(zombie, "nest", "window cannot be climbed", h.exclude)
        return true
    end
    h.climbs = (h.climbs or 0) + 1
    if string.find(tostring(zombie:getCurrentStateName()), "WalkToward") then
        -- stop it first, it climbs at the next check
        Zombies.stopMoving(zombie)
        zombie:setVariable("bMoving", false)
        return true
    end
    if not h.toldToClimb then
        h.toldToClimb = true
        Zombies.story(zombie, "climbs in")
        if H.Brain then H.Brain.count("told to climb in") end
    end
    -- Its path still ends at the square outside: it climbed in, back out to that square and in again (test 97)
    local pfb = zombie:getPathFindBehavior2()
    if pfb then pfb:cancel() end
    zombie:setPath2(nil)
    zombie:setVariable("bPathfind", false)
    zombie:setVariable("bMoving", false)
    if instanceof(w, "IsoWindowFrame") then zombie:climbThroughWindowFrame(w) else zombie:climbThroughWindow(w) end
    return true
end

local function startLeg(zombie, h, why)
    local leg = h.plan.legs[h.leg]
    zombie:setUseless(false)
    h.lastX, h.lastY, h.stuck = zombie:getX(), zombie:getY(), 0
    if Zombies.isSitting(zombie) then
        -- make it stand up first (the same call the game uses when a zombie turns to a sound)
        zombie:setTurnAlertedValues(leg.x, leg.y)
        h.getUpUntil = getTimestampMs() + Zombies.GETUP_MS
        Zombies.story(zombie, "sitting, standing up")
        H.info("homing", H.zid(zombie) .. " is sitting: alerted it to stand up before walking to " .. leg.label
            .. " [" .. why .. "] | " .. H.describe(zombie))
        return
    end
    h.getUpUntil = nil
    if h.legStarted ~= h.leg then
        -- a new leg: progress is measured towards its point from here
        h.legStarted, h.bestDist, h.progressAt, h.hijacks, h.reissued = h.leg, nil, getTimestampMs(), 0, 0
    end
    if climbIn(zombie, h, leg) then return end
    if leg.sound then
        -- a sound goal: the game lets the zombie thump the window/door in its way (see Nests.lua)
        zombie:pathToSound(leg.x, leg.y, leg.z)
    else
        zombie:pathToLocation(leg.x, leg.y, leg.z)
    end
    Zombies.story(zombie, string.format("leg %d %s %.0f tiles [%s]", h.leg, leg.label, distTo(zombie, leg), why))
    H.info("homing", H.zid(zombie) .. " leg " .. h.leg .. "/" .. #h.plan.legs .. " " .. leg.label .. " -> "
        .. leg.x .. "," .. leg.y .. "," .. leg.z .. string.format(" (%.1f tiles) [%s] | ", distTo(zombie, leg), why) .. H.describe(zombie))
end

local function nextLeg(zombie, h, why, leg)
    h.leg, h.retries = leg or h.leg + 1, 0
    startLeg(zombie, h, why)
end

-- Is the zombie at the end of this leg? In front of an entrance (leg.approach) only the very square counts:
-- from the one beside it the game leads the zombie through the closed window beside the open one (test 95).
local function atLegEnd(zombie, leg, dist)
    if math.floor(zombie:getZ()) ~= leg.z then return false end
    if leg.approach then return math.floor(zombie:getX()) == leg.x and math.floor(zombie:getY()) == leg.y end
    -- (nor asleep on it with someone in its eyes: that is a chase, see updateHoming)
    if leg.spot and (zombie:getTarget() or sharesWithSleeper(zombie)) then return false end
    return dist <= Zombies.ARRIVE_DIST and (not leg.inside or Zombies.isIndoors(zombie))
        and (not leg.outside or not Zombies.isIndoors(zombie))
end

local function insideOf(zombie, def)
    local sq = zombie:getCurrentSquare()
    local b = sq and sq:getBuilding()
    return b ~= nil and b:getDef():getIDString() == def:getIDString()
end

-- Follow a plan from Nests.planFor and fall asleep at the end (see updateHoming for failures).
function Zombies.walkPlan(zombie, plan, why)
    if plan.kind == "here" or #plan.legs == 0 then
        Zombies.sleep(zombie, "arrived: already inside")
        return
    end
    local d = Zombies.data(zombie)
    d.state, d.plan = (plan.kind == "exit") and "leaving" or "homing", plan.kind
    local h = Zombies.homing[zombie]
    if not h then
        Zombies.story(zombie, string.format("%s at %.0f,%.0f,%d %s, %s, plan %s", why, zombie:getX(), zombie:getY(),
            math.floor(zombie:getZ()), Zombies.isIndoors(zombie) and "indoors" or "outdoors",
            H.hidden(zombie:getCurrentSquare()) and "unseen" or "IN SIGHT", plan.kind))
    end
    local replans, exclude = 0, {}
    if h then replans, exclude = h.replans, h.exclude end
    h = {
        plan = plan, leg = 1, retries = 0, replans = replans, exclude = exclude,
        startX = h and h.startX or zombie:getX(), startY = h and h.startY or zombie:getY(),
        startedAt = h and h.startedAt or getTimestampMs(),
        deadline = h and h.deadline or getTimestampMs() + Zombies.MAX_TRIP_MS,
    }
    Zombies.homing[zombie] = h
    watch(zombie, "homing")
    -- Still thumping from the night: a new path does not end that, it would thump on for THUMP_GIVEUP_MS
    -- without a step and go to sleep in the street (test 87).
    if string.find(tostring(zombie:getCurrentStateName()), "Thump") then Zombies.stopMoving(zombie) end
    startLeg(zombie, h, why)
end

-- Awake indoors and about to sleep where it is (Brain): true if it walks to a free tile first.
function Zombies.stepAside(zombie)
    if zombie:isUseless() or Zombies.isSitting(zombie) then return false end
    local leg = freeTileLeg(zombie)
    if not leg then return false end
    Zombies.walkPlan(zombie, { kind = "nest", def = zombie:getCurrentSquare():getBuilding():getDef(), legs = { leg } },
        "its tile is taken")
    local h = Zombies.homing[zombie]
    if h then h.spots = 1 end
    return true
end

-- On a walk, where it would fall asleep now: the same. true if it walks on.
local function spotNext(zombie, h)
    if h.plan.kind == "exit" or (h.spots or 0) >= Zombies.SPOT_MAX then return false end
    local leg = freeTileLeg(zombie)
    if not leg then return false end
    h.spots = (h.spots or 0) + 1
    h.plan.legs[#h.plan.legs + 1] = leg
    if H.Brain then H.Brain.count("its tile is taken: walks to a free one") end
    nextLeg(zombie, h, "its tile is taken", #h.plan.legs)
    return true
end

local function giveUp(zombie, h, reason)
    local secs = (getTimestampMs() - h.startedAt) / 1000
    H.info("homing", H.zid(zombie) .. string.format(" GAVE UP (%s) after %.0f s: %s", h.plan.kind, secs, reason))
    if h.plan.kind == "exit" then
        Zombies.release(zombie, "could not get outside: " .. reason)
    elseif Config.get("InstantWhenUnseen") and H.unwatched(zombie:getCurrentSquare())
        and Zombies.placeInNest(zombie, "gave up walking, " .. H.unwatchedWhy(zombie:getCurrentSquare()), H.unwatched) then
        return  -- nobody sees it: into a room instead of asleep in the street
    else
        Zombies.sleep(zombie, "gave up: " .. reason)
    end
end

-- Inside the building, but not in the room it was going to (a closed inner door, no stairs): others try
-- another room for a while. Not for the room behind the entrance: there it is only the crowd.
local function roomMissed(h)
    local room, e = h.plan.room, h.plan.entrance
    if not room or not e or room:getZ() == 0 and room:isInside(e.x, e.y, 0) then return end
    H.Nests.noWayTo(room)
    if H.Brain then H.Brain.count(room:getZ() < 0 and "did not get to the basement" or "did not get to the room") end
end

-- The current leg failed (path lost or stuck) after all retries.
local function atBuilding(zombie, def)
    local x, y, r = zombie:getX(), zombie:getY(), Zombies.ENTRANCE_NEAR
    return x >= def:getX() - r and x <= def:getX2() + r and y >= def:getY() - r and y <= def:getY2() + r
end

-- thumped: it stood thumping something in its way (it is stopped by now)
local function legFailed(zombie, h, reason, thumped)
    local leg = h.plan.legs[h.leg]
    H.info("homing", H.zid(zombie) .. " leg " .. h.leg .. " " .. leg.label .. " FAILED: " .. reason .. " | " .. H.describe(zombie))
    Zombies.story(zombie, "leg " .. h.leg .. " FAILED: " .. reason)
    if H.Brain then H.Brain.count("walk leg failed") end
    if leg.spot then
        if not spotNext(zombie, h) then Zombies.sleep(zombie, "arrived: no way to a free tile") end
        return
    end
    local progress = math.sqrt((zombie:getX() - h.startX) ^ 2 + (zombie:getY() - h.startY) ^ 2)
    local entering = h.plan.kind == "nest" or h.plan.kind == "breakin"
    if entering and h.leg > 1 and Zombies.isIndoors(zombie) then
        if not leg.entrance then roomMissed(h) end      -- (at the entrance it has not tried the room yet)
        Zombies.sleep(zombie, "arrived: inside, room tile unreachable")
    elseif progress < Zombies.MIN_PROGRESS and not (thumped and entering and h.replans < Zombies.MAX_REPLANS) then
        -- it never really moved: do not blame the entrance (that blocked it for everybody else)
        giveUp(zombie, h, string.format("the zombie does not move (%.1f tiles in total), state %s",
            progress, tostring(zombie:getCurrentStateName())))
    elseif entering then
        -- could not get in: this entrance is no good, try again (same building's other entrances or another one)
        -- Test 86: a zombie stuck in a jam at one house marked the only window of a garage 36 tiles away as
        -- blocked, for everybody. Far from the entrance: only this zombie looks elsewhere.
        local e = h.plan.entrance
        -- (nor when it never moved: test 87, two zombies thumping at a wall 0 tiles from their start)
        if progress >= Zombies.MIN_PROGRESS
            and (zombie:getX() - e.x - 0.5) ^ 2 + (zombie:getY() - e.y - 0.5) ^ 2 <= Zombies.ENTRANCE_NEAR ^ 2 then
            H.Nests.markBlocked(h.plan.def, e)
        elseif atBuilding(zombie, h.plan.def) then
            -- at the walls of this very building: another door or window of it. Test 88: three zombies stuck
            -- beside a door of a building with 12 open ones, the only one near, slept in the street.
            h.exclude[e.x .. "," .. e.y] = true
        else
            h.exclude[h.plan.def:getIDString()] = true
        end
        if h.replans >= Zombies.MAX_REPLANS then
            giveUp(zombie, h, "no reachable nest after " .. h.replans .. " replans")
            return
        end
        h.replans = h.replans + 1
        if #H.Nests.entrances(h.plan.def).open == 0 then h.exclude[h.plan.def:getIDString()] = true end
        local plan = H.Nests.planFor(zombie:getX(), zombie:getY(), h.exclude, zombie:getZ())
        if not plan then
            giveUp(zombie, h, "no other building")
            return
        end
        Zombies.walkPlan(zombie, plan, "replan " .. h.replans)
    else
        giveUp(zombie, h, leg.label .. " unreachable")
    end
end

-- Walk this leg with a sound goal from now on, so the zombie breaks what blocks its path (the game lets
-- a zombie thump only when chasing or following a sound, see Nests.lua). Only if BreakIn allows doors:
-- the game does not let us choose what gets thumped. true if switched.
local function breakThrough(leg)
    -- never inside a nest on the way to a room: that is through the building's own doors (test 8:
    -- zombies already inside knocked out inner doors to reach a random room tile)
    -- nor on the way to the square outside an entrance: nothing there is to be broken
    if leg.sound or leg.approach or leg.inside and not leg.entrance or Config.get("BreakIn") < 3 then return false end
    leg.sound = true
    return true
end

-- 3 s after sitting a zombie down: is it really sitting? (the log says what the game made of it)
Zombies.poseChecks = setmetatable({}, { __mode = "k" })

-- The game made a new zombie out of this object (OnZombieCreate; it reuses unloaded ones): drop what we
-- keep by the object for the zombie it was, a walk above all (it would go on walking the old one's way).
function Zombies.forget(zombie)
    Zombies.homing[zombie] = nil
    Zombies.poseChecks[zombie] = nil
    stories[zombie] = nil
end
local function checkPoses(now)
    for zombie, at in pairs(Zombies.poseChecks) do
        if now >= at then
            Zombies.poseChecks[zombie] = nil
            local ok = zombie:isSitAgainstWall() and string.find(tostring(zombie:getCurrentStateName()), "Sitting") ~= nil
            H.debug("pose", H.zid(zombie) .. (ok and " sits: OK" or " does NOT sit")
                .. ": sitAgainstWall " .. tostring(zombie:isSitAgainstWall()) .. ", onFloor " .. tostring(zombie:isOnFloor())
                .. ", state " .. tostring(zombie:getCurrentStateName()) .. " | " .. H.describeDebug(zombie))
            if H.Brain then H.Brain.count(ok and "pose check: sitting" or "pose check: NOT sitting") end
        end
    end
end

local lastCheck = 0
local function updateHoming()
    local now = getTimestampMs()
    if now - lastCheck < Zombies.CHECK_MS then return end
    lastCheck = now
    checkPoses(now)
    for zombie, h in pairs(Zombies.homing) do
        if zombie:isDead() or not zombie:getCurrentSquare() then
            H.info("homing", H.zid(zombie) .. " cancelled (dead or unloaded)")
            Zombies.storyEnd(zombie, zombie:isDead() and "DIED" or "UNLOADED while walking")
            Zombies.homing[zombie] = nil
        elseif H.Brain and not H.Brain.isManaged(zombie) then
            -- another mod took it over while it walked (Bandits makes bandits out of zombies): let go,
            -- without touching it (its sleep flag and path are that mod's now)
            H.info("homing", H.zid(zombie) .. " let go: another mod keeps this zombie now")
            Zombies.storyEnd(zombie, "TAKEN by another mod")
            Zombies.homing[zombie] = nil
        else
            local leg = h.plan.legs[h.leg]
            local dist = distTo(zombie, leg)
            local step = math.sqrt((zombie:getX() - h.lastX) ^ 2 + (zombie:getY() - h.lastY) ^ 2)
            h.lastX, h.lastY = zombie:getX(), zombie:getY()
            if step < 0.05 then h.stuck = h.stuck + 1 else h.stuck = 0 end
            local pfb = zombie:getPathFindBehavior2()
            local hasGoal = pfb and (pfb:isGoalLocation() or pfb:isGoalSound())
            -- The zombie's own idle wandering can replace our path with its own (self-test 2: a zombie
            -- that was climbing a fence got a wander goal and walked off for 40 s). Ours = target on our leg.
            local ours = hasGoal and math.abs(pfb:getTargetX() - leg.x) <= 1.5 and math.abs(pfb:getTargetY() - leg.y) <= 1.5
            local stateName = tostring(zombie:getCurrentStateName())
            local busy = string.find(stateName, "Climb") or string.find(stateName, "Fall") or string.find(stateName, "Stagger") or string.find(stateName, "GetUp")
                or string.find(stateName, "Thump")
            if not string.find(stateName, "Thump") then h.thumpStart = nil end
            if H.Log.verbose() then
                H.trace("homing", H.zid(zombie) .. string.format(" leg %d dist %.1f moved %.2f stuck %ds goal %s ours %s | ",
                    h.leg, dist, step, h.stuck, tostring(hasGoal), tostring(ours)) .. H.describe(zombie))
            end

            if not h.bestDist or dist < h.bestDist - 1 then
                h.bestDist, h.progressAt, h.hijacks, h.retries = dist, now, 0, 0
            elseif string.find(stateName, "Climb") then
                h.progressAt = now      -- climbing through a window or over a fence is progress too
            end
            if leg.barricade and string.find(stateName, "Thump") then
                if not h.hammerStart then
                    h.hammerStart = now
                    if H.Brain then H.Brain.count("started on a barricade") end
                end
                -- out of sight the usual limits stay: its walk is then finished instantly somewhere else
                if now - h.hammerStart < Zombies.BARRICADE_MS and not H.unwatched(zombie:getCurrentSquare()) then
                    h.progressAt, h.retries, h.hijacks = now, 0, 0
                    h.deadline = math.max(h.deadline, now + Zombies.BREAK_TIMEOUT_MS)
                end
            end
            local entering = h.plan.kind == "nest" or h.plan.kind == "breakin"
            local allowance = leg.sound and Zombies.BREAK_TIMEOUT_MS or (entering and h.leg > 1 and leg.inside and not leg.entrance)
                and Zombies.ROOM_LEG_MS or Zombies.NO_PROGRESS_MS

            -- Nobody sees it: finish the walk now (into a nest / out to the street), no more pathfinding.
            -- Saves CPU with big populations, and no zombie stays stuck out of sight for long.
            if not busy and not h.getUpUntil and not Zombies.isSitting(zombie)
                and Config.get("InstantWhenUnseen") and H.unwatched(zombie:getCurrentSquare()) then
                h.unseen = (h.unseen or 0) + 1
            else
                h.unseen = 0
            end
            local finished = false
            -- fast-forward: at once (one check is a game quarter-hour at speed 4)
            if h.unseen >= Zombies.UNSEEN_FINISH_S or (h.unseen > 0 and H.fastForward()) then
                h.unseen = 0
                local why = string.format("walk finished %s after %.0f s",
                    H.hidden(zombie:getCurrentSquare()) and "out of sight" or "at once (fast-forward)", (now - h.startedAt) / 1000)
                if h.plan.kind == "exit" then
                    finished = Zombies.placeOutside(zombie, why, H.unwatched)
                elseif leg.spot then
                    Zombies.sleep(zombie, "arrived: nest, unseen")      -- steps off a shared tile by itself now
                    finished = true
                else
                    finished = Zombies.placeInNest(zombie, why, H.unwatched, nil, h.plan.room)
                end
                if finished and H.Brain then
                    H.Brain.count(H.fastForward() and "walk finished at once (fast-forward)" or "walk finished out of sight")
                end
            end

            local gettingUp = h.getUpUntil ~= nil
            if finished then
                -- moved and asleep / released: nothing else to do
            elseif gettingUp and now < h.getUpUntil then
                -- standing up, give it time
            elseif gettingUp then
                if Zombies.isSitting(zombie) then
                    giveUp(zombie, h, "did not stand up")
                else
                    H.info("homing", H.zid(zombie) .. " stood up")
                    startLeg(zombie, h, "stood up")
                end
            elseif not busy and atLegEnd(zombie, leg, dist) then
                if leg.breaking and h.hammerStart then
                    H.info("homing", H.zid(zombie) .. string.format(" GOT THROUGH the barricade after %.0f s", (now - h.hammerStart) / 1000))
                    if H.Brain then H.Brain.count("got through a barricade") end
                    h.hammerStart = nil
                end
                if h.leg < #h.plan.legs then
                    H.info("homing", H.zid(zombie) .. " reached " .. leg.label)
                    nextLeg(zombie, h, "next leg")
                else
                    local secs = (now - h.startedAt) / 1000
                    H.info("homing", H.zid(zombie) .. string.format(" ARRIVED (%s) after %.0f s", h.plan.kind, secs))
                    if h.plan.kind == "exit" then
                        Zombies.release(zombie, "arrived outside")
                    elseif not spotNext(zombie, h) then
                        if h.plan.room and h.plan.room:getZ() < 0 and H.Brain then H.Brain.count("walked down to a basement") end
                        Zombies.sleep(zombie, "arrived: " .. h.plan.kind)
                    end
                end
            elseif not busy and leg.approach and insideOf(zombie, h.plan.def) then
                -- in the building already, through another open window: straight on to the room
                nextLeg(zombie, h, "got inside on the way", #h.plan.legs)
            elseif now > h.deadline then
                giveUp(zombie, h, string.format("walking for over %.0f s", Zombies.MAX_TRIP_MS / 1000))
            elseif now - h.progressAt > allowance then
                legFailed(zombie, h, string.format("no closer to %s for %.0f s", leg.label, (now - h.progressAt) / 1000))
            elseif h.plan.kind ~= "exit" and zombie:getTarget() then
                -- it saw someone: chasing wins over going to bed; Brain sends it again once it loses the target
                local d = Zombies.data(zombie)
                Zombies.homing[zombie] = nil
                d.state, d.sleepReason = "awake", nil
                H.info("homing", H.zid(zombie) .. string.format(" DISTRACTED after %.0f s: chasing a target, walk cancelled | ",
                    (now - h.startedAt) / 1000) .. H.describe(zombie))
                Zombies.storyEnd(zombie, "DISTRACTED: chasing " .. tostring(zombie:getTarget()))
            elseif busy and string.find(stateName, "Thump") and not leg.sound
                and now - (h.thumpStart or now) >= Zombies.THUMP_GIVEUP_MS then
                -- The pathfinder routes through closed doors, and the game lets a walking zombie thump a door
                -- in its way even on a location goal (test 18: at dusk, zombies leaving in sight thumped inner
                -- doors for 60 s). This leg may not break anything: stop.
                local secs = (now - h.thumpStart) / 1000
                Zombies.stopMoving(zombie)
                h.thumpStart = nil
                if H.Brain then H.Brain.count("stopped thumping on a walk that may not break") end
                Zombies.story(zombie, string.format("thumped %.0f s on the way, stopped", secs))
                H.info("homing", H.zid(zombie) .. string.format(" thumped %.0f s on a leg that may not break (%s), stopped | ", secs, leg.label)
                    .. H.describe(zombie))
                if h.plan.kind == "exit" then
                    Zombies.release(zombie, "the way out is through a closed door: awake inside")
                else
                    legFailed(zombie, h, string.format("thumping a closed door for %.0f s", secs), true)
                end
            elseif busy then
                if string.find(stateName, "Thump") then h.thumpStart = h.thumpStart or now end
                if string.find(stateName, "Thump") and not h.thumping then
                    h.thumping = true
                    Zombies.story(zombie, "breaking " .. leg.label)
                    H.info("homing", H.zid(zombie) .. string.format(" is BREAKING the way in (%s) after %.0f s | ", leg.label,
                        (now - h.startedAt) / 1000) .. H.describe(zombie))
                end
                h.stuck = 0     -- climbing a fence or getting up: let the animation finish, then check again
            elseif climbIn(zombie, h, leg) then
                -- told again, or sent to another entrance
            elseif hasGoal and ours and h.stuck >= 1 and h.reissued < Zombies.MAX_REISSUES
                and string.find(stateName, "ZombieIdle") then
                -- The order got lost: given in the moment its last path ended, and the game clears the walking
                -- flags at the end of a path (PathFindState). It stood there until STUCK_SECONDS (test 96).
                h.reissued = h.reissued + 1
                startLeg(zombie, h, "stands idle, told again")
            elseif hasGoal and not ours then
                -- Only interruptions without progress count (the counter is reset when the zombie gets closer).
                -- The game takes over only an idle zombie, so our path has already ended: usually in front of a
                -- closed window or door the pathfinder routed it through (test 7: around the police station
                -- and up to its closed front window). From the second one on: break through.
                h.hijacks = (h.hijacks or 0) + 1
                if leg.approach and h.hijacks > Zombies.MAX_RETRIES then
                    nextLeg(zombie, h, "cannot get right in front of it")
                elseif h.hijacks > Zombies.MAX_HIJACKS then
                    legFailed(zombie, h, "path replaced by wandering " .. h.hijacks .. " times")
                else
                    local how = (h.hijacks >= 2 and breakThrough(leg)) and ", breaking through" or ""
                    startLeg(zombie, h, string.format("path replaced by wandering (to %.0f,%.0f), #%d%s",
                        pfb:getTargetX(), pfb:getTargetY(), h.hijacks, how))
                end
            elseif not hasGoal or h.stuck >= Zombies.STUCK_SECONDS then
                local reason = (not hasGoal) and "path goal lost" or ("stuck " .. h.stuck .. " s")
                if entering and leg.inside and not leg.entrance and Zombies.isIndoors(zombie) then
                    -- inside the nest already, only the room tile is not reachable: sleep here
                    if not leg.spot then roomMissed(h) end
                    if not spotNext(zombie, h) then
                        Zombies.sleep(zombie, "arrived: inside, stopped on the way to the room (" .. reason .. ")")
                    end
                elseif h.retries < Zombies.MAX_RETRIES then
                    h.retries = h.retries + 1
                    -- stuck: most likely in front of a closed window or door the path goes through
                    local how = breakThrough(leg) and ", breaking through" or ""
                    startLeg(zombie, h, "retry " .. h.retries .. " after " .. reason .. how)
                elseif leg.approach then
                    -- a crowd or something solid on that square: try to get in from here
                    nextLeg(zombie, h, "cannot get right in front of it, " .. reason)
                else
                    legFailed(zombie, h, reason)
                end
            end
        end
    end
end

Events.OnTick.Add(H.Perf.wrap("walks", updateHoming))

-- Instant moves: a zombie nobody is looking at is moved straight to where it was going.
-- teleportTo alone is not enough: it changes the position but the zombie stays listed on its old square
-- (ensureOnTile does nothing when it has one), and the game saves zombies by the squares that list
-- them: when the area unloaded and loaded again the zombie was back where it started, asleep in the
-- street (test 9: 39 such zombies, most exactly at their old spot). setCurrent + setMovingSquareNow
-- move it to the new square's list, like walking does.
local function teleport(zombie, sq)
    local tx, ty, tz = sq:getX(), sq:getY(), sq:getZ()
    Zombies.stopMoving(zombie)
    zombie:teleportTo(tx, ty, tz)
    zombie:setX(tx + 0.5)
    zombie:setY(ty + 0.5)
    zombie:setLastX(tx + 0.5)
    zombie:setLastY(ty + 0.5)
    zombie:setCurrent(sq)
    zombie:setMovingSquareNow()
    return sq:getMovingObjects():contains(zombie)
end

-- Into a free room of a nearby building and asleep. ok(square) decides which rooms are out of sight.
-- true if done; false, reason if no room (Nests.roomSpot says what it tried).
-- room: try this one first (the room it was walking to). Test 87: all 9 zombies on their way down to a
-- basement went out of sight inside the house and were moved to any room around, none to the basement.
function Zombies.placeInNest(zombie, why, ok, mayPack, room)
    local tx, ty, tz, def, roomName, sq, provider
    if room then tx, ty, tz, def, roomName, sq = H.Nests.spotInRoom(room, ok) end
    if tx then
        if tz < 0 and H.Brain then H.Brain.count("finished its walk in a basement, unseen") end
    else
        local t0 = getTimestampMs()
        tx, ty, tz, def, roomName, sq, provider = H.Nests.roomSpot(zombie:getX(), zombie:getY(), ok, zombie:getZ(), mayPack)
        H.Perf.addInside("room search", t0)
    end
    if not tx then return false, ty end
    local movedAt = getTimestampMs()
    local fromX, fromY, fromZ = zombie:getX(), zombie:getY(), math.floor(zombie:getZ())
    local listed = teleport(zombie, sq)
    -- a provided nest may be outdoors: Brain must not move the zombie "into a building" from there
    Zombies.data(zombie).providedNest = provider
    if H.Log.verbose() then
        H.debug("place", string.format("%s INTO NEST %.1f,%.1f,%d -> %d,%d,%d room '%s' of %s (%.0f tiles) [%s]%s",
            H.zid(zombie), fromX, fromY, fromZ, tx, ty, tz, tostring(roomName), def and def:getIDString() or "no building",
            math.sqrt((tx - fromX) ^ 2 + (ty - fromY) ^ 2), why, listed and "" or " NOT LISTED ON THE NEW SQUARE"))
    end
    if Zombies.homing[zombie] then Zombies.story(zombie, "moved into room '" .. tostring(roomName) .. "' (" .. why .. ")") end
    Zombies.sleep(zombie, "placed in a nest (" .. why .. ")")
    H.Perf.addInside("move and sleep", movedAt)
    return true
end

-- Night: out to a free street square near it and released. true if done; false, reason if none.
function Zombies.placeOutside(zombie, why, ok)
    local tx, ty, sq = H.Nests.streetSpot(zombie:getX(), zombie:getY(), ok)
    if not tx then return false, "no free unseen street tile within 20 tiles" end
    local fromX, fromY, fromZ = zombie:getX(), zombie:getY(), math.floor(zombie:getZ())
    local listed = teleport(zombie, sq)
    if H.Log.verbose() then
        H.debug("place", string.format("%s OUT TO STREET %.1f,%.1f,%d -> %d,%d,0 (%.0f tiles) [%s]%s", H.zid(zombie),
            fromX, fromY, fromZ, tx, ty, math.sqrt((tx - fromX) ^ 2 + (ty - fromY) ^ 2), why,
            listed and "" or " NOT LISTED ON THE NEW SQUARE"))
    end
    if Zombies.homing[zombie] then Zombies.story(zombie, "moved out to the street (" .. why .. ")") end
    Zombies.release(zombie, "placed outside (" .. why .. ")")
    return true
end

-- Commands -----------------------------------------------------------------------------------------

-- Apply an action to a zombie this Lua state decides for.
-- "nest": walk to the nearest open building and sleep inside (see Nests.planFor for the fallbacks).
-- "leave": wake up and walk out of the building to the street, then roam freely.
-- exclude: buildings and entrances not to be chosen, action "nest" (or nil)
function Zombies.apply(zombie, action, why, exclude)
    why = why or "command"
    if action == "sleep" then
        Zombies.sleep(zombie, why)
    elseif action == "wake" then
        Zombies.wake(zombie, why, why)
    elseif action == "nest" then
        local sitting = Zombies.isSitting(zombie)
        if sitting and Zombies.isIndoors(zombie) then
            Zombies.sleep(zombie, "sitting: resting in place, indoors")
            return
        end
        local plan = H.Nests.planFor(zombie:getX(), zombie:getY(), exclude, zombie:getZ())
        if sitting and (not plan or plan.kind == "wall") then
            -- nothing to get into: it stays sitting where it is (it is already against a wall)
            Zombies.sleep(zombie, "sitting: resting in place, no shelter")
        elseif plan then
            Zombies.walkPlan(zombie, plan, why)
        else
            Zombies.sleep(zombie, why .. ", no building nearby")
        end
    elseif action == "leave" then
        -- wake and walk out to the street; outdoors already: just release
        local sq = zombie:getCurrentSquare()
        local plan = sq and sq:getBuilding() and H.Nests.exitFor(zombie:getX(), zombie:getY(), zombie:getZ())
        if plan and plan.legs[2] and plan.legs[2].breaking then
            -- every way out is closed: it stays inside, awake, rather than break a window in front of the
            -- player (test 15: 42 zombies in the police station thumped windows from 20:05 to 22:00, at
            -- game speed 4). Unseen zombies never get here, they are moved out (Brain).
            if H.Brain then H.Brain.count("no open way out, awake inside") end
            Zombies.release(zombie, why .. ", no open way out: awake inside")
        elseif plan then
            zombie:setUseless(false)
            Zombies.walkPlan(zombie, plan, why)
        else
            Zombies.release(zombie, why .. ((sq and sq:getBuilding()) and ", no street tile found" or ", already outside"))
        end
    else
        H.warn("zombie", "unknown action " .. tostring(action))
    end
end

-- Apply an action to any zombie: here if we own it, otherwise through the server to its owner.
-- Returns "local" or "server".
function Zombies.command(zombie, action, why)
    if Zombies.isOwnedHere(zombie) then
        Zombies.apply(zombie, action, why)
        return "local"
    end
    local args = { id = zombie:getOnlineID(), action = action, why = why }
    H.info("net", "send zombie command " .. action .. " for remote " .. H.describe(zombie))
    sendClientCommand(getPlayer(), H.Net.MODULE, H.Net.ZOMBIE, args)
    return "server"
end

return Zombies
