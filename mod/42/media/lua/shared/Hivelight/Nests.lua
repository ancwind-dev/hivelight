-- Nests: where zombies spend the day. Any building, basements preferred.
--
-- Zombies cannot open doors, so a building is a nest only if it has an open way in: an open or broken
-- door, or an open / smashed / glassless window, not barricaded (self-test 1: all three zombies walked to
-- a closed house, could not get in and wandered off).
--
-- Break-in (sandbox BreakIn): with no open building around, zombies break a closed window or door the
-- vanilla way. The game makes a walking zombie thump whatever stands in its path only when it chases
-- someone, the sandbox "thump no chasing" is on, or its path goal is a SOUND (IsoZombie.tryThump), while
-- the zombie pathfinder always routes through doors and windows (PathFindRequest.canThump = true for
-- every zombie). So the break-in leg is walked with pathToSound: from the square outside the chosen
-- window/door to the square inside it.
--   BreakIn 1: nothing   2: windows   3: windows and doors   4: also barricaded ones
--
-- Nests.planFor(x, y, exclude, z, nestOnly) returns a plan the zombie follows leg by leg:
--   kind "nest":  legs = entrance (inside square next to the open door/window), then a tile in that room;
--                 both legs count as reached only when the zombie stands inside the building (leg.inside)
--   kind "breakin": no open building nearby: outside the closed window/door, through it (sound goal), a room tile
--   kind "wall":  nothing to get into: one leg to an outdoor square right next to a building wall
--   kind "here":  the zombie already stands inside a building (any floor, basements too): sleep in place
-- or nil when there is no building at all within SEARCH_RADIUS. nestOnly: only a "nest" plan or nil,
-- or "breakin", quietly (Brain asks this for zombies sleeping outdoors, to move them in once a door is opened).
--
-- Building outlines come from map metadata (the same on every machine); doors and windows need the
-- squares loaded, which they are around zombies a player can see. Entrance scans are cached CACHE_MS.

require "Hivelight/Core"
require "Hivelight/Config"
require "Hivelight/Bus"
local H = Hivelight
local Config, Bus = H.Config, H.Bus

-- Other mods may refuse squares for instant moves (API.addPlaceFilter), e.g. a spawn chooser that deletes
-- every zombie around a fresh arrival.
local function placeAllowed(sq) return Bus.allow("PlaceFilter", sq) end

local Nests = {
    SEARCH_RADIUS = 40,
    MAX_CANDIDATES = 10,
    OPEN_DETOUR = 15,           -- walk this much further to an open building rather than break into a closer one
    DOOR_PENALTY = 4,           -- tiles: windows break faster than doors
    BARRICADE_PENALTY = 10,
    CACHE_MS = 30000,
    CACHE_PARTIAL_MS = 5000,    -- scans with unloaded squares (right after loading) are redone sooner
    WALL_SEARCH = 12,           -- how far around the zombie to look for a building wall
    cache = {},         -- building id string -> { t, open = { entrances }, total, missing }
}
H.Nests = Nests

local found = ArrayList.new()

-- Cache -------------------------------------------------------------------------------------------
-- Building outlines and rooms are map data: they never change during a game. Asking the meta grid for
-- the buildings around a point (Java, walks the cells) and sorting them was most of a move's cost
-- (test 16: moves of 5-19 ms). Lists are kept per AREA x AREA block of the map and radius; each call
-- re-sorts the block's list by the exact distance from its own point (cheap Lua arithmetic).
Nests.AREA = 16
Nests.AREA_CACHE_MAX = 400      -- blocks kept; the cache is dropped when it grows past this
Nests.BAD_ROOM_MS = 10000       -- a room with no free square found is skipped this long
Nests.UNLOADED_ROOM_MS = 700    -- the same for a room whose squares are not loaded yet (test 31: 3000 was
                                -- longer than a car takes from the edge of the loaded area into sight)
local areas, areaCount = {}, 0
local badRooms = {}             -- RoomDef id -> { untilMs, why = "blocked" | "unloaded" }
local capacities = {}           -- RoomDef id -> zombies it holds
Nests.stats = { listHits = 0, listMisses = 0, badRoomSkips = 0 }

local function defsAround(x, y, r)
    local bx, by = math.floor(x / Nests.AREA), math.floor(y / Nests.AREA)
    local key = r .. ":" .. bx .. ":" .. by
    local defs = areas[key]
    if defs then
        Nests.stats.listHits = Nests.stats.listHits + 1
        return defs
    end
    Nests.stats.listMisses = Nests.stats.listMisses + 1
    -- the whole block plus r around it: any point of the block sees every building within r
    local x1, y1 = bx * Nests.AREA - r, by * Nests.AREA - r
    local size = Nests.AREA + 2 * r
    found:clear()
    getWorld():getMetaGrid():getBuildingsIntersecting(x1, y1, size, size, found)
    defs = {}
    for i = 0, found:size() - 1 do defs[#defs + 1] = found:get(i) end
    if areaCount >= Nests.AREA_CACHE_MAX then areas, areaCount = {}, 0 end
    areas[key], areaCount = defs, areaCount + 1
    return defs
end

-- Buildings within r of (x, y), nearest first: { { def = BuildingDef, d = squared distance } }.
-- Other mods may take buildings out (API.addNestFilter); refused counts them.
local function buildingsNear(x, y, r)
    local list, refused, r2 = {}, 0, r * r
    for _, def in ipairs(defsAround(x, y, r)) do
        local dx = (x < def:getX() and def:getX() - x) or (x > def:getX2() and x - def:getX2()) or 0
        local dy = (y < def:getY() and def:getY() - y) or (y > def:getY2() and y - def:getY2()) or 0
        local d = dx * dx + dy * dy
        if d <= r2 then
            if Bus.allow("NestFilter", def) then
                list[#list + 1] = { def = def, d = d }
            else
                refused = refused + 1
            end
        end
    end
    table.sort(list, function(a, b) return a.d < b.d end)
    return list, refused
end
Nests.buildingsNear = buildingsNear

function Nests.cacheText()
    local st = Nests.stats
    local bad, now = 0, getTimestampMs()
    for _, b in pairs(badRooms) do if b.untilMs > now and b.why == "blocked" then bad = bad + 1 end end
    return string.format("nest cache: %d map blocks, building lists reused %d / searched %d, rooms skipped as full of obstacles %d (now %d)",
        areaCount, st.listHits, st.listMisses, st.badRoomSkips, bad)
end

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end

local function defKey(def) return def:getIDString() end

local function defText(def)
    return "building " .. def:getIDString() .. " (" .. def:getX() .. "," .. def:getY() .. " - " .. def:getX2() .. "," .. def:getY2() .. ")"
end

-- Is this object a door or window, can a zombie pass it now, and what breaking it takes
-- (level: 2 a window, 3 a door, 4 anything barricaded; compared with the sandbox BreakIn).
local function classify(o)
    if instanceof(o, "IsoDoor") then
        local barr = o:isBarricaded()
        return "door", (o:IsOpen() or o:isDestroyed()) and not barr, barr and 4 or 3
    elseif instanceof(o, "IsoWindow") then
        local barr = o:isBarricaded()
        return "window", (o:IsOpen() or o:isSmashed() or o:isGlassRemoved() or o:isDestroyed()) and not barr, barr and 4 or 2
    elseif instanceof(o, "IsoWindowFrame") and not o:hasWindow() then
        local barr = o:isBarricaded()
        return "window frame", not barr, 4
    elseif instanceof(o, "IsoThumpable") and o:isDoor() then
        local barr = o:isBarricaded()
        return "built door", o:IsOpen() and not barr, barr and 4 or 3
    end
    return nil
end

local function inBuilding(sq) return sq ~= nil and sq:getBuilding() ~= nil end

-- Scan the ground floor outline of a building (plus one tile around it) for doors and windows that lead
-- outside. Returns { open = {...}, total = n, missing = squares not loaded }.
function Nests.entrances(def)
    local key = defKey(def)
    local now = getTimestampMs()
    local c = Nests.cache[key]
    if c and now - c.t < (c.missing > 0 and Nests.CACHE_PARTIAL_MS or Nests.CACHE_MS) then return c end

    local cell = getCell()
    local res = { t = now, open = {}, total = 0, missing = 0, closed = {} }   -- closed: entrances with a level
    for x = def:getX() - 1, def:getX2() do
        for y = def:getY() - 1, def:getY2() do
            local sq = cell:getGridSquare(x, y, 0)
            if not sq then
                res.missing = res.missing + 1
            else
                local objs = sq:getObjects()
                for i = 0, objs:size() - 1 do
                    local o = objs:get(i)
                    local kind, open, level = classify(o)
                    if kind then
                        local other = o:isNorth() and cell:getGridSquare(x, y - 1, 0) or cell:getGridSquare(x - 1, y, 0)
                        local inA, inB = inBuilding(sq), inBuilding(other)
                        if other and inA ~= inB then
                            local inside, outside = inA and sq or other, inA and other or sq
                            local e = { x = inside:getX(), y = inside:getY(), z = 0, kind = kind, level = level,
                                ox = outside:getX(), oy = outside:getY() }
                            res.total = res.total + 1
                            if open then
                                res.open[#res.open + 1] = e
                            else
                                res.closed[#res.closed + 1] = e
                            end
                        end
                    end
                end
            end
        end
    end
    Nests.cache[key] = res
    local openText = {}
    for _, e in ipairs(res.open) do openText[#openText + 1] = e.kind .. "@" .. e.x .. "," .. e.y end
    local closedCount = {}
    for _, e in ipairs(res.closed) do closedCount[e.kind] = (closedCount[e.kind] or 0) + 1 end
    local closedText = {}
    for k, v in pairs(closedCount) do closedText[#closedText + 1] = k .. " " .. v end
    H.debug("nest", defText(def) .. ": " .. res.total .. " exterior doors/windows, open: "
        .. (#openText > 0 and table.concat(openText, " ") or "none")
        .. ", closed: " .. (#closedText > 0 and table.concat(closedText, ", ") or "none")
        .. (res.missing > 0 and (", " .. res.missing .. " squares not loaded") or ""))
    return res
end

-- Forget a blocked entrance (a zombie could not get through it) until the next scan.
function Nests.markBlocked(def, entrance)
    local c = Nests.cache[defKey(def)]
    if not c then return end
    for _, list in ipairs({ c.open, c.closed }) do
        for i, e in ipairs(list) do
            if e.x == entrance.x and e.y == entrance.y then
                table.remove(list, i)
                H.info("nest", defText(def) .. ": entrance " .. e.kind .. "@" .. e.x .. "," .. e.y .. " marked blocked")
                return
            end
        end
    end
end

-- A random tile inside the room that contains (x, y, z); nil if not found.
local function tileInRoom(x, y, z)
    local room = getWorld():getMetaGrid():getRoomAt(x, y, z)
    if not room then return nil end
    for _ = 1, 12 do
        local tx = ZombRand(room:getX(), room:getX2())
        local ty = ZombRand(room:getY(), room:getY2())
        if room:isInside(tx, ty, z) then
            local sq = getCell():getGridSquare(tx, ty, z)
            if not sq or H.emptySquare(sq) then return tx, ty, z, room end
        end
    end
    return nil
end
Nests.tileInRoom = tileInRoom

-- An outdoor free square right next to a building (a wall, a porch) nearest to x, y; nil if none loaded.
-- The building's bounding box is not enough: inside it there are yards, porches and parking lots
-- (police station: zombies in front of it "arrived at the wall" without taking a step).
local function wallSpot(x, y)
    local cell = getCell()
    local cx, cy = math.floor(x), math.floor(y)
    for r = 0, Nests.WALL_SEARCH do
        local best, bestD
        for dx = -r, r do
            for dy = -r, r do
                if math.max(math.abs(dx), math.abs(dy)) == r then
                    local sq = cell:getGridSquare(cx + dx, cy + dy, 0)
                    if sq and not sq:getBuilding() and H.emptySquare(sq) then
                        if inBuilding(cell:getGridSquare(cx + dx + 1, cy + dy, 0)) or inBuilding(cell:getGridSquare(cx + dx - 1, cy + dy, 0))
                            or inBuilding(cell:getGridSquare(cx + dx, cy + dy + 1, 0)) or inBuilding(cell:getGridSquare(cx + dx, cy + dy - 1, 0)) then
                            local d = dx * dx + dy * dy
                            if not bestD or d < bestD then best, bestD = sq, d end
                        end
                    end
                end
            end
        end
        if best then return best:getX(), best:getY() end
    end
    return nil
end

function Nests.planFor(x, y, exclude, z, nestOnly)
    exclude = exclude or {}
    z = math.floor(z or 0)
    local where = string.format("%.1f,%.1f,%d", x, y, z)

    local here = getCell():getGridSquare(math.floor(x), math.floor(y), z)
    if inBuilding(here) then
        if nestOnly then return nil end
        H.info("nest", "for " .. where .. ": already inside a building, sleeping here")
        return { kind = "here", legs = {} }
    end

    local r = Nests.SEARCH_RADIUS
    local list = buildingsNear(x, y, r)
    if #list == 0 then
        if not nestOnly then H.info("nest", "for " .. where .. ": no building within " .. r .. " tiles") end
        return nil
    end

    local allowed = Config.get("BreakIn")
    local skipped = {}
    local open, breakin     -- best open building, best closed entrance to break
    for i = 1, math.min(Nests.MAX_CANDIDATES, #list) do
        local def = list[i].def
        if not exclude[defKey(def)] then
            local ent = Nests.entrances(def)
            if #ent.open > 0 and not open then
                local best, bestD
                for _, e in ipairs(ent.open) do
                    local d = (e.x - x) ^ 2 + (e.y - y) ^ 2
                    if not bestD or d < bestD then best, bestD = e, d end
                end
                open = { def = def, e = best, d = math.sqrt(list[i].d) }
            end
            if allowed >= 2 then
                for _, e in ipairs(ent.closed) do
                    if e.level <= allowed then
                        local score = math.sqrt((e.ox + 0.5 - x) ^ 2 + (e.oy + 0.5 - y) ^ 2)
                            + (e.level == 3 and Nests.DOOR_PENALTY or 0) + (e.level == 4 and Nests.BARRICADE_PENALTY or 0)
                        if not breakin or score < breakin.score then breakin = { def = def, e = e, score = score } end
                    end
                end
            end
            if #ent.open == 0 then
                skipped[#skipped + 1] = def:getIDString() .. " " .. (ent.total == 0 and "no doors/windows found" or "closed")
                    .. (ent.missing > 0 and " (partly unloaded)" or "")
            end
        end
    end
    local skippedText = #skipped > 0 and (" | closed: " .. table.concat(skipped, "; ")) or ""

    if open and (not breakin or open.d <= breakin.score + Nests.OPEN_DETOUR) then
        local def, best = open.def, open.e
        local plan = { kind = "nest", def = def, entrance = best,
            legs = { { x = best.x, y = best.y, z = best.z, inside = true, entrance = true, label = "entrance (" .. best.kind .. ")" } } }
        local rx, ry, rz, room = tileInRoom(best.x, best.y, best.z)
        if rx then
            plan.legs[2] = { x = rx, y = ry, z = rz, inside = true, label = "room '" .. tostring(room:getName()) .. "'" }
        end
        H.info("nest", "for " .. where .. ": " .. defText(def) .. string.format(", %.1f tiles", open.d)
            .. ", enter by " .. best.kind .. " at " .. best.x .. "," .. best.y
            .. (rx and (", then room '" .. tostring(room:getName()) .. "' tile " .. rx .. "," .. ry) or ", no room tile found")
            .. skippedText)
        return plan
    end

    if breakin then
        local def, e = breakin.def, breakin.e
        local plan = { kind = "breakin", def = def, entrance = e, legs = {
            { x = e.ox, y = e.oy, z = 0, label = "outside the " .. e.kind },
            { x = e.x, y = e.y, z = 0, inside = true, entrance = true, sound = true, breaking = true, label = "break in through the " .. e.kind },
        } }
        local rx, ry, rz, room = tileInRoom(e.x, e.y, 0)
        if rx then
            plan.legs[3] = { x = rx, y = ry, z = rz, inside = true, label = "room '" .. tostring(room:getName()) .. "'" }
        end
        H.info("nest", "for " .. where .. ": BREAK IN " .. defText(def) .. " through the " .. e.kind
            .. (e.level == 4 and " (barricaded)" or "") .. " at " .. e.x .. "," .. e.y
            .. string.format(" (score %.1f)", breakin.score)
            .. (open and string.format(", open %s is %.1f tiles away", defText(open.def), open.d) or ", no open building")
            .. skippedText)
        return plan
    end

    if nestOnly then return nil end

    -- No open building: sleep against an outside wall (the nearest loaded one, else the nearest building's outline).
    local def = list[1].def
    local wx, wy = wallSpot(x, y)
    local how = "next to a wall"
    if not wx then
        wx = clamp(math.floor(x), def:getX() - 1, def:getX2())
        wy = clamp(math.floor(y), def:getY() - 1, def:getY2())
        how = "at the outline of " .. defText(def) .. " (no wall loaded nearby)"
    end
    local breakText = ({ "off", "windows", "windows and doors", "everything" })[allowed] or tostring(allowed)
    H.info("nest", "for " .. where .. ": nothing to get into among " .. math.min(Nests.MAX_CANDIDATES, #list)
        .. " nearest buildings, sleeping " .. how .. " at " .. wx .. "," .. wy
        .. " | breaking in: " .. breakText .. skippedText)
    return { kind = "wall", def = def, legs = { { x = wx, y = wy, z = 0, label = "wall" } } }
end

-- Instant moves (Brain: zombies nobody can see): a free loaded square in a room of a building near
-- (x, y), any floor or basement, accepted by ok(square), never in a building a player stands in.
-- Rooms have a capacity (one zombie per TILES_PER_ZOMBIE tiles of floor): test 11 packed 20 zombies into
-- one small house (5 in a closet) and at night they jammed its only window for hours. When every room
-- near is full, a second pass allows OVERFILL times the capacity (huge populations), then nothing.
-- Returns x, y, z, def, room name, square; or nil, reason (what was tried and why it failed, for the log).
-- roomSpotIn also returns, on failure, how many buildings it found within r (third value).
Nests.PLACE_RADIUS = 25
Nests.PLACE_RADIUS_FAR = 60     -- nothing within PLACE_RADIUS (fields, outskirts: test 12, 552 tries): look this far
Nests.PLACE_RADIUS_RURAL = 120  -- still fewer than PLACE_BUILDINGS buildings found (country roads, test 21: a sleeper
                                -- 61 tiles from the only house stood asleep on the road all day): look this far
Nests.PLACE_BUILDINGS = 12      -- nearest buildings tried
Nests.PLACE_ROOMS = 8           -- rooms tried per building
Nests.TILES_PER_ZOMBIE = 6
Nests.OVERFILL = 3
Nests.OCCUPANCY_MS = 2000

-- zombies per room (RoomDef id string), counted from the loaded zombie list, kept for OCCUPANCY_MS
local occupancy, occupancyAt = {}, 0
local function roomCounts()
    local now = getTimestampMs()
    if now - occupancyAt < Nests.OCCUPANCY_MS then return occupancy end
    occupancy, occupancyAt = {}, now
    local list = getCell():getZombieList()
    for i = 0, list:size() - 1 do
        local sq = list:get(i):getCurrentSquare()
        local room = sq and sq:getRoom()
        local def = room and room:getRoomDef()
        if def then
            local k = def:getIDString()
            occupancy[k] = (occupancy[k] or 0) + 1
        end
    end
    return occupancy
end

-- A free floor square of a room, picked at random from its rectangles. RoomDef:getFreeSquare() only
-- says "nil": test 12 had rooms failing as "not loaded" next to the player (it wants squares free of
-- characters too, and crowded six-months-later houses rarely have one). nil, "unloaded" / "blocked".
local function freeSquareIn(room)
    local rects = room:getRects()
    local n = rects and rects:size() or 0
    if n == 0 then return nil, "unloaded" end
    local cell, z = getCell(), room:getZ()
    local loaded = false
    for _ = 1, 16 do
        local r = rects:get(ZombRand(n))
        local sq = cell:getGridSquare(r:getX() + ZombRand(math.max(1, r:getW())), r:getY() + ZombRand(math.max(1, r:getH())), z)
        if sq then
            loaded = true
            if sq:getBuilding() and sq:getRoom() and H.emptySquare(sq) then return sq end
        end
    end
    return nil, loaded and "blocked" or "unloaded"
end

function Nests.roomCapacity(room)
    local key = room:getIDString()
    local cap = capacities[key]
    if not cap then
        cap = math.max(1, math.floor((room:getArea() or 0) / Nests.TILES_PER_ZOMBIE))
        capacities[key] = cap
    end
    return cap
end

-- Nest providers (API.registerNestProvider): other mods' own sleeping places, asked before the
-- buildings. fn(x, y, z) returns a square (or nil); it must be empty, out of sight (ok) and not refused.
Nests.providers = {}
function Nests.addProvider(owner, fn)
    Nests.providers[#Nests.providers + 1] = { owner = tostring(owner), fn = fn }
end

local function providedSpot(x, y, z, ok)
    for _, p in ipairs(Nests.providers) do
        local fine, sq, name = pcall(p.fn, x, y, z)
        if not fine then
            if not p.warned then
                p.warned = true
                H.warn("nest", "nest provider of " .. p.owner .. " failed: " .. tostring(sq))
            end
        elseif sq and H.emptySquare(sq) and ok(sq) and placeAllowed(sq) then
            return sq, p.owner, name
        end
    end
    return nil
end

local roomSpotIn
-- Returns x, y, z, BuildingDef (nil for a provided spot outside buildings), name, square, provider owner.
function Nests.roomSpot(x, y, ok, z)
    if #Nests.providers > 0 then
        local sq, owner, name = providedSpot(x, y, math.floor(z or 0), ok)
        if sq then
            local b = sq:getBuilding()
            return sq:getX(), sq:getY(), sq:getZ(), b and b:getDef() or nil,
                tostring(name or "nest") .. " (from " .. owner .. ")", sq, owner
        end
    end
    -- set by roomSpotIn: true when every room tried failed only because it is not loaded yet (the zombie is
    -- at the edge of the loaded area; Brain then tries again soon)
    Nests.lastUnloadedOnly = nil
    local tx, ty, tz, def, name, sq = roomSpotIn(x, y, ok, Nests.PLACE_RADIUS)
    if tx then return tx, ty, tz, def, name, sq end
    local text = "within " .. Nests.PLACE_RADIUS .. ": " .. tostring(ty)
    local seen
    tx, ty, tz, def, name, sq = roomSpotIn(x, y, ok, Nests.PLACE_RADIUS_FAR)
    if tx then return tx, ty, tz, def, name, sq end
    text, seen = text .. "; within " .. Nests.PLACE_RADIUS_FAR .. ": " .. tostring(ty), tz
    -- a wider ring only helps when the far one did not already offer the nearest PLACE_BUILDINGS
    if seen < Nests.PLACE_BUILDINGS then
        tx, ty, tz, def, name, sq = roomSpotIn(x, y, ok, Nests.PLACE_RADIUS_RURAL)
        if tx then return tx, ty, tz, def, name .. " (searched up to " .. Nests.PLACE_RADIUS_RURAL .. " tiles)", sq end
        text = text .. "; within " .. Nests.PLACE_RADIUS_RURAL .. ": " .. tostring(ty)
    end
    return nil, text
end

roomSpotIn = function(x, y, ok, r)
    local skip = {}
    for _, p in ipairs(H.players()) do
        local sq = p:getCurrentSquare()
        local b = sq and sq:getBuilding()
        if b and b:getDef() then skip[defKey(b:getDef())] = true end
    end
    local near, filtered = buildingsNear(x, y, r)
    local list, skipped = {}, 0
    for _, e in ipairs(near) do
        if skip[defKey(e.def)] then skipped = skipped + 1 else list[#list + 1] = e end
    end
    if #list == 0 then
        return nil, "no building within " .. r .. " tiles" .. (skipped > 0 and " (except the player's)" or "")
            .. (filtered > 0 and (" (" .. filtered .. " refused by another mod)") or ""), 0
    end
    local counts = roomCounts()
    local now = getTimestampMs()
    local tried, unloaded, blocked, full, seen, refused = 0, 0, 0, 0, 0, 0
    for pass = 1, 2 do
        local limit = pass == 1 and 1 or Nests.OVERFILL
        for i = 1, math.min(Nests.PLACE_BUILDINGS, #list) do
            local rooms = list[i].def:getRooms()
            local n = rooms and rooms:size() or 0
            local start = n > 0 and ZombRand(n) or 0
            for k = 0, math.min(Nests.PLACE_ROOMS, n) - 1 do
                local room = rooms:get((start + k) % n)
                local key = room:getIDString()
                tried = tried + 1
                if (counts[key] or 0) >= Nests.roomCapacity(room) * limit then
                    full = full + 1
                elseif badRooms[key] and now < badRooms[key].untilMs then
                    -- skipped for the reason it failed last time (test 21: rooms not loaded yet were
                    -- reported to the next zombies as "no free square")
                    if badRooms[key].why == "blocked" then
                        blocked = blocked + 1
                        Nests.stats.badRoomSkips = Nests.stats.badRoomSkips + 1
                    else
                        unloaded = unloaded + 1
                    end
                else
                    local sq, why = freeSquareIn(room)
                    if not sq then
                        local blockedNow = why == "blocked"
                        badRooms[key] = { untilMs = now + (blockedNow and Nests.BAD_ROOM_MS or Nests.UNLOADED_ROOM_MS),
                            why = blockedNow and "blocked" or "unloaded" }
                        if why == "blocked" then blocked = blocked + 1 else unloaded = unloaded + 1 end
                    elseif not ok(sq) then
                        seen = seen + 1
                    elseif not placeAllowed(sq) then
                        refused = refused + 1
                    else
                        counts[key] = (counts[key] or 0) + 1
                        return sq:getX(), sq:getY(), sq:getZ(), list[i].def, room:getName()
                            .. (pass == 2 and " (overfilled)" or ""), sq
                    end
                end
            end
        end
    end
    if blocked + full + seen + refused > 0 then Nests.lastUnloadedOnly = false
    elseif unloaded > 0 and Nests.lastUnloadedOnly == nil then Nests.lastUnloadedOnly = true end
    return nil, string.format("%d buildings, %d room tries: not loaded %d, no free square %d, full %d, in sight %d, refused by another mod %d",
        math.min(Nests.PLACE_BUILDINGS, #list), tried, unloaded, blocked, full, seen, refused), #list
end

local function streetTile(x, y, rmin, rmax, awayX, awayY, ok)
    local cell = getCell()
    local base = awayX and math.atan2(y - awayY, x - awayX) or nil
    for _ = 1, 24 do
        local angle = base and (base + (ZombRand(121) - 60) * math.pi / 180) or (ZombRand(360) * math.pi / 180)
        local r = ZombRand(rmin, rmax + 1)
        local tx, ty = math.floor(x + math.cos(angle) * r), math.floor(y + math.sin(angle) * r)
        local sq = cell:getGridSquare(tx, ty, 0)
        if sq and sq:isOutside() and not sq:getBuilding() and H.emptySquare(sq) and (not ok or ok(sq)) and placeAllowed(sq) then return tx, ty, r, sq end
    end
    return nil
end

-- Night: the way out of the building the zombie stands in. kind "exit".
-- A random street tile is not enough: the zombie pathfinder routes through CLOSED doors and windows
-- (canThump) and a zombie walking to a location does not break them, so it walked up to the nearest
-- closed door from inside and stood there (test 5: 36 of 47 zombies never got out). So:
--   open door/window in this building: walk to it, step outside, then a few tiles on into the street
--   none, and BreakIn allows: break out through the nearest closed one (sound goal, like breaking in)
--   otherwise: a random street tile, as before
-- nil if the zombie is not in a building or nothing was found.
-- Instant moves at night: a free outdoor square 3..20 tiles from (x, y) accepted by ok(square),
-- nearer ones first. Returns x, y, square or nil.
function Nests.streetSpot(x, y, ok)
    for _, band in ipairs({ { 3, 8 }, { 8, 14 }, { 14, 20 } }) do
        local tx, ty, _, sq = streetTile(x, y, band[1], band[2], nil, nil, ok)
        if tx then return tx, ty, sq end
    end
    return nil
end

function Nests.exitFor(x, y, z)
    local where = string.format("%.1f,%.1f,%d", x, y, math.floor(z or 0))
    local sq = getCell():getGridSquare(math.floor(x), math.floor(y), math.floor(z or 0))
    local building = sq and sq:getBuilding()
    local def = building and building:getDef()
    if def then
        local cx, cy = (def:getX() + def:getX2()) / 2, (def:getY() + def:getY2()) / 2
        local ent = Nests.entrances(def)
        local best, bestD
        for _, e in ipairs(ent.open) do
            local d = (e.x - x) ^ 2 + (e.y - y) ^ 2
            if not bestD or d < bestD then best, bestD = e, d end
        end
        local breaking = false
        if not best then
            local allowed = Config.get("BreakIn")
            for _, e in ipairs(ent.closed) do
                if e.level <= allowed then
                    local d = (e.x - x) ^ 2 + (e.y - y) ^ 2 + (e.level == 3 and Nests.DOOR_PENALTY ^ 2 or 0)
                    if not bestD or d < bestD then best, bestD = e, d end
                end
            end
            breaking = best ~= nil
        end
        if best then
            local plan = { kind = "exit", def = def, entrance = best, legs = {
                { x = best.x, y = best.y, z = 0, sound = breaking, label = "to the " .. best.kind },
                { x = best.ox, y = best.oy, z = 0, outside = true, sound = breaking, breaking = breaking,
                    label = (breaking and "break out through the " or "out through the ") .. best.kind },
            } }
            local tx, ty = streetTile(best.ox, best.oy, 3, 8, cx, cy)
            if tx then plan.legs[3] = { x = tx, y = ty, z = 0, label = "street" } end
            H.info("nest", "exit for " .. where .. ": " .. (breaking and "BREAK OUT" or "out") .. " through the "
                .. best.kind .. " at " .. best.x .. "," .. best.y .. " of " .. defText(def)
                .. (tx and (", then street " .. tx .. "," .. ty) or ", no street tile beyond it"))
            return plan
        end
        H.info("nest", "exit for " .. where .. ": " .. defText(def) .. " has no open way out"
            .. (#ent.closed > 0 and " and breaking out is off for its doors/windows" or " and no doors/windows found")
            .. ", trying a random street tile")
    end
    local tx, ty, r = streetTile(x, y, 8, 20)
    if tx then
        H.debug("nest", string.format("exit for %s: street tile %d,%d (%d tiles)", where, tx, ty, r))
        return { kind = "exit", legs = { { x = tx, y = ty, z = 0, label = "street" } } }
    end
    H.info("nest", "exit for " .. where .. ": no free outdoor tile found")
    return nil
end

return Nests
