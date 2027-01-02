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
--   kind "nest":  legs = the square outside the open door/window (leg.approach), the entrance (inside square
--                 next to it), then a tile in that room; the last two count as reached only when the zombie
--                 stands inside the building (leg.inside).
--                 The approach (test 95): the pathfinder counts closed and boarded windows as a way through, so
--                 a zombie sent straight inside took the window next to the open one and hammered on it.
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
require "Hivelight/Hives"
local H = Hivelight
local Config, Bus, Hives = H.Config, H.Bus, H.Hives

-- Other mods may refuse squares for instant moves (API.addPlaceFilter), e.g. a spawn chooser that deletes
-- every zombie around a fresh arrival.
local function placeAllowed(sq) return Bus.allow("PlaceFilter", sq) end

local Nests = {
    SEARCH_RADIUS = 40,
    MAX_CANDIDATES = 10,
    OPEN_DETOUR = 15,           -- walk this much further to an open building rather than break into a closer one
    DOOR_PENALTY = 4,           -- tiles: windows break faster than doors
    BARRICADE_PENALTY = 20,     -- planks hold for minutes: walk this much further to a plain window or door
    CACHE_MS = 30000,
    CACHE_PARTIAL_MS = 5000,    -- scans with unloaded squares (right after loading) are redone sooner
    FULL_DETOUR = 15,           -- on foot: walk this much further rather than into a house that is at its norm
    CROWD_DETOUR = 1,           -- on foot: a door or window counts this much further per zombie walking to it
    ROOM_FAR = 15,              -- on foot: a room this many tiles from the entrance counts as one norm fuller
    NO_ENTRY_MS = 600000,       -- an open window the game does not let a zombie climb through is left out this long
    ROOM_RETRY_MS = 120000,     -- a room a walker could not get to (a closed inner door) is left out this long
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
local hiveCapacities = {}       -- the same with BigHives on, for the rooms of a big hive (false: not in one)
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
    return string.format("nest cache: %d map blocks, building lists reused %d / searched %d, rooms skipped as full of obstacles %d (now %d), packed at once in a full area %d, to the reserve at once from a full area %d, rooms with no way in %d, houses passed by at once %d | moved into nests %d: basements %d, rooms with no window %d (such rooms known %d), small ones with one window %d",
        areaCount, st.listHits, st.listMisses, st.badRoomSkips, bad, st.packedFast or 0, st.fullFast or 0, st.sealed or 0, st.houseSkips or 0,
        st.placed or 0, st.placedBelow or 0, st.placedDark or 0, st.darkRooms or 0, st.placedDim or 0)
end

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end

local function defKey(def) return def:getIDString() end

-- Players' homes: a building a player is in, or was in during the last PLAYER_HOME_MS, gets no zombies
-- moved or walking into it by day. Test 40: the player stepped out of the start house, it stopped being
-- "the player's building" at once, and in the start grace (sight not counted) 51 zombies were moved into
-- it behind them; footsteps woke them and they came out after the player.
Nests.PLAYER_HOME_MS = 30 * 60 * 1000
local playerHomes = {}          -- building id -> last time a player was inside (ms)

-- A basement added to a house is a building of its own under it (its own BuildingDef, no ground floor).
local function hasGround(def)
    local rooms = def:getRooms()
    for i = 0, rooms:size() - 1 do if rooms:get(i):getZ() == 0 then return true end end
    return false
end
local function overlap(a, b)
    return a:getX() < b:getX2() and a:getX2() > b:getX() and a:getY() < b:getY2() and a:getY2() > b:getY()
end

-- The basement of a player's home is home too, and the house above a basement: its ids.
local homeParts = {}            -- building id -> { ids }
local function partsOf(def)
    local key = def:getIDString()
    local ids = homeParts[key]
    if not ids then
        ids = { key }
        local ground = hasGround(def)
        for _, d in ipairs(defsAround(def:getX(), def:getY(), Nests.SEARCH_RADIUS)) do
            if d ~= def and overlap(d, def) and (not ground or not hasGround(d)) then ids[#ids + 1] = d:getIDString() end
        end
        homeParts[key] = ids
    end
    return ids
end
function Nests.notePlayerHomes()
    local now = getTimestampMs()
    for _, p in ipairs(H.players()) do
        local sq = p:getCurrentSquare()
        local b = sq and sq:getBuilding()
        local def = b and b:getDef()
        if def then
            for _, id in ipairs(partsOf(def)) do playerHomes[id] = now end
        end
    end
end
function Nests.isPlayerHome(def)
    local t = playerHomes[def:getIDString()]
    return t ~= nil and getTimestampMs() - t < Nests.PLAYER_HOME_MS
end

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

-- The window or empty window frame of an entrance (nil: a door, or not loaded), and whether it is open now
function Nests.windowOf(e)
    local out, into = getCell():getGridSquare(e.ox, e.oy, 0), getCell():getGridSquare(e.x, e.y, 0)
    if not out or not into then return nil end
    local o = out:getWindowTo(into) or out:getWindowFrameTo(into)
    if not o then return nil end
    local kind, open = classify(o)
    if not kind then return nil end
    return o, open
end

local noEntry = {}      -- "x,y" of the inside square -> until (ms), see Nests.noWayIn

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
                            if (noEntry[e.x .. "," .. e.y] or 0) > now then
                                -- open, but nobody gets through
                            elseif open then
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

-- An open window the game does not let a zombie climb through (furniture behind it): nobody is sent there for a while
function Nests.noWayIn(def, e)
    noEntry[e.x .. "," .. e.y] = getTimestampMs() + Nests.NO_ENTRY_MS
    Nests.markBlocked(def, e)
end

-- A random tile inside the room that contains (x, y, z); nil if not found.
-- taken: tiles other walkers are going to ("x,y,z"), or nil
local function tileOf(room, taken)
    local z = room:getZ()
    for _ = 1, 12 do
        local tx = ZombRand(room:getX(), room:getX2())
        local ty = ZombRand(room:getY(), room:getY2())
        if room:isInside(tx, ty, z) then
            local sq = getCell():getGridSquare(tx, ty, z)
            if (not sq or H.emptySquare(sq)) and not (taken and taken[tx .. "," .. ty .. "," .. z]) then return tx, ty, z, room end
        end
    end
    return nil
end

local function tileInRoom(x, y, z)
    local room = getWorld():getMetaGrid():getRoomAt(x, y, z)
    if not room then return nil end
    return tileOf(room)
end

-- Walks (test 86). A walker took the nearest open building and slept in the room behind its nearest window,
-- however many were there: 84 zombies in a garage with a norm of 7, up to 8 on a tile, the last ones
-- thumped the windows beside the jam and slept in the street. Nobody ever walked down to a basement. Now
-- the sleepers and the ones on their way are counted, as for the instant moves.
local roomCounts                -- below
local noWay = {}                -- RoomDef id -> until (ms): a walker inside the building did not get there

function Nests.noWayTo(room) noWay[room:getIDString()] = getTimestampMs() + Nests.ROOM_RETRY_MS end

-- Zombies on their way in: by room, by entrance ("x,y"), and the tiles they go to ("x,y,z")
local function heading()
    local rooms, doors, tiles = {}, {}, {}
    for zombie, h in pairs(H.Zombies and H.Zombies.homing or {}) do
        local p = h.plan
        if p.room and p.entrance then
            local k, e = p.room:getIDString(), p.entrance.x .. "," .. p.entrance.y
            local last = p.legs[#p.legs]
            tiles[last.x .. "," .. last.y .. "," .. last.z] = true
            local outside = h.leg < #p.legs         -- on the last leg it is counted where it stands,
            if outside then doors[e] = (doors[e] or 0) + 1 end
            if outside or math.floor(zombie:getZ()) ~= p.room:getZ() then       -- but for the stairs
                rooms[k] = (rooms[k] or 0) + 1
            end
        end
    end
    return rooms, doors, tiles
end

-- The rooms a walker may choose in a building: its ground floor and basements, and the basement under it
-- that is a building of its own (hasGround), entered through the house.
local function walkRooms(def, list)
    local out = {}
    local function add(d, below)
        local rooms = d:getRooms()
        for i = 0, rooms:size() - 1 do
            local room = rooms:get(i)
            local z = room:getZ()
            if (z < 0 or z == 0 and not below) and (noWay[room:getIDString()] or 0) < getTimestampMs()
                and Nests.roomSealed(room) == false then
                out[#out + 1] = room
            end
        end
    end
    add(def, false)
    for _, e in ipairs(list) do
        local d = e.def
        if d ~= def and overlap(d, def) and not Nests.isPlayerHome(d) and not hasGround(d) then
            add(d, true)
        end
    end
    return out
end

-- How full these rooms are, 1 = at the norm; walkers on their way count too.
local function fill(rooms, counts, coming)
    local n, norm = 0, 0
    for _, room in ipairs(rooms) do
        local k = room:getIDString()
        n, norm = n + (counts[k] or 0) + (coming[k] or 0), norm + Nests.roomCapacity(room)
    end
    return norm > 0 and n / norm or 0
end

-- Where in the building to sleep: a basement below its norm, else the room behind the entrance while it is
-- below its norm, else the emptiest room, near ones first. x, y, z, room; nil: no free tile found.
-- Test 88: in a building 65 tiles long the emptiest room was up to 58 tiles and many closed doors away;
-- 35 zombies thumped an inner door or got stuck and slept in the passages.
local function walkSpot(rooms, e, counts, coming, taken)
    local order = {}
    local first = getWorld():getMetaGrid():getRoomAt(e.x, e.y, 0)
    for _, room in ipairs(rooms) do
        local k = room:getIDString()
        local f = ((counts[k] or 0) + (coming[k] or 0)) / Nests.roomCapacity(room)
        if f < 1 then
            if room:getZ() < 0 then f = f - 2 elseif first and k == first:getIDString() then f = -1 end
        end
        local dx = math.max(math.max(room:getX() - e.x, e.x - room:getX2() + 1), 0)
        local dy = math.max(math.max(room:getY() - e.y, e.y - room:getY2() + 1), 0)
        f = f + math.sqrt(dx * dx + dy * dy) / Nests.ROOM_FAR
        order[#order + 1] = { room = room, f = f }
    end
    table.sort(order, function(a, b) return a.f < b.f end)
    for i = 1, math.min(Nests.PLACE_ROOMS, #order) do
        local x, y, z, room = tileOf(order[i].room, taken)
        if x then return x, y, z, room end
    end
    return tileInRoom(e.x, e.y, 0)
end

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

    local nearest = list[1].def
    -- big hives (sandbox BigHives) count as WALK_BONUS tiles nearer
    local bonus = {}
    if Hives.enabled() then
        local any = false
        for _, e in ipairs(list) do
            if Hives.info(e.def) and Hives.draws(e.def) then
                any, bonus[e.def] = true, Hives.WALK_BONUS
                e.d = math.max(0, math.sqrt(e.d) - Hives.WALK_BONUS) ^ 2
            end
        end
        if any then table.sort(list, function(a, b) return a.d < b.d end) end
    end

    local allowed = Config.get("BreakIn")
    local skipped = {}
    local open, breakin     -- best open building, best closed entrance to break
    local packed            -- every room of it overfilled: only when there is nothing else, the least full
    local counts = roomCounts()
    local coming, atDoor, taken = heading()
    for i = 1, math.min(Nests.MAX_CANDIDATES, #list) do
        local def = list[i].def
        if not exclude[defKey(def)] and not Nests.isPlayerHome(def) then
            local ent = Nests.entrances(def)
            local rooms = (#ent.open > 0 or allowed >= 2 and #ent.closed > 0) and walkRooms(def, list) or {}
            local full = fill(rooms, counts, coming)
            local extra = full >= 1 and Nests.FULL_DETOUR or 0
            local over = full >= (Hives.is(def) and Hives.OVERFILL or Nests.OVERFILL)
            if #ent.open > 0 then
                local best, bestD
                for _, e in ipairs(ent.open) do
                    local key = e.x .. "," .. e.y
                    local d = math.sqrt((e.x - x) ^ 2 + (e.y - y) ^ 2) + (atDoor[key] or 0) * Nests.CROWD_DETOUR
                    if not exclude[key] and (not bestD or d < bestD) then best, bestD = e, d end
                end
                local c = { def = def, e = best, d = math.sqrt(list[i].d) + extra, rooms = rooms, full = full }
                if not best then
                    -- this zombie got stuck on its way to each of them
                elseif over then
                    if not packed or full < packed.full then packed = c end
                elseif not open or c.d < open.d then
                    open = c
                end
            end
            if allowed >= 2 and not over then
                for _, e in ipairs(ent.closed) do
                    if e.level <= allowed and not exclude[e.x .. "," .. e.y] then
                        local score = math.sqrt((e.ox + 0.5 - x) ^ 2 + (e.oy + 0.5 - y) ^ 2)
                            + (e.level == 3 and Nests.DOOR_PENALTY or 0) + (e.level == 4 and Nests.BARRICADE_PENALTY or 0)
                            - (bonus[def] or 0) + extra
                        if not breakin or score < breakin.score then breakin = { def = def, e = e, score = score, rooms = rooms } end
                    end
                end
            end
            if over then
                skipped[#skipped + 1] = def:getIDString() .. string.format(" full (%.1f of its norm)", full)
            elseif #ent.open == 0 then
                skipped[#skipped + 1] = def:getIDString() .. " " .. (ent.total == 0 and "no doors/windows found" or "closed")
                    .. (ent.missing > 0 and " (partly unloaded)" or "")
            end
        end
    end
    local skippedText = #skipped > 0 and (" | not taken: " .. table.concat(skipped, "; ")) or ""
    -- (a sleeper in the street does not get up for a packed house)
    if not open and not breakin and not nestOnly then open = packed end

    if open and (not breakin or open.d <= breakin.score + Nests.OPEN_DETOUR) then
        local def, best = open.def, open.e
        local plan = { kind = "nest", def = def, entrance = best,
            legs = {
                { x = best.ox, y = best.oy, z = best.z, approach = true, label = "outside the " .. best.kind },
                { x = best.x, y = best.y, z = best.z, inside = true, entrance = true, label = "entrance (" .. best.kind .. ")" },
            } }
        local rx, ry, rz, room = walkSpot(open.rooms, best, counts, coming, taken)
        if rx then
            plan.room = room
            plan.legs[3] = { x = rx, y = ry, z = rz, inside = true, label = "room '" .. tostring(room:getName()) .. "'" }
        end
        H.info("nest", "for " .. where .. ": " .. defText(def) .. string.format(", %.1f tiles", open.d)
            .. ", enter by " .. best.kind .. " at " .. best.x .. "," .. best.y
            .. (rx and (", then room '" .. tostring(room:getName()) .. "' tile " .. rx .. "," .. ry .. "," .. rz) or ", no room tile found")
            .. string.format(", %.1f of its norm", open.full) .. skippedText)
        return plan
    end

    if breakin then
        local def, e = breakin.def, breakin.e
        local plan = { kind = "breakin", def = def, entrance = e, legs = {
            { x = e.ox, y = e.oy, z = 0, approach = true, label = "outside the " .. e.kind },
            { x = e.x, y = e.y, z = 0, inside = true, entrance = true, sound = true, breaking = true, barricade = e.level == 4,
                label = "break in through the " .. e.kind .. (e.level == 4 and " (barricaded)" or "") },
        } }
        local rx, ry, rz, room = walkSpot(breakin.rooms, e, counts, coming, taken)
        if rx then
            plan.room = room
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
    local def = nearest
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
-- near is full, a second pass allows OVERFILL times the capacity (huge populations). Then farther
-- buildings up to PLACE_RADIUS_RURAL, then (last resort) the nearest loaded room with no cap at all.
-- Returns x, y, z, def, room name, square; or nil, reason (what was tried and why it failed, for the log).
-- roomSpotIn also returns, on failure, how many buildings it found within r (third value).
Nests.PLACE_RADIUS = 25
Nests.PLACE_RADIUS_FAR = 60     -- nothing within PLACE_RADIUS (fields, outskirts: test 12, 552 tries): look this far
Nests.PLACE_RADIUS_RURAL = 120  -- still fewer than PLACE_BUILDINGS buildings found (country roads, test 21: a sleeper
                                -- 61 tiles from the only house stood asleep on the road all day): look this far
Nests.PLACE_BUILDINGS = 12      -- nearest buildings tried
Nests.FAR_BATCHES = 3           -- then up to PLACE_RADIUS_RURAL, this many more batches of PLACE_BUILDINGS (test 36)
Nests.PLACE_ROOMS = 8           -- rooms tried per building
Nests.TILES_PER_ZOMBIE = 6
Nests.OVERFILL = 3
Nests.OCCUPANCY_MS = 2000

-- zombies per room (RoomDef id string), counted from the loaded zombie list, kept for OCCUPANCY_MS
local occupancy, occupancyAt = {}, 0
-- Houses where the search passes every room by without a look, for the first pass (the norm) and the second
-- (overfilled): building or room order -> how many rooms for each reason, untilMs (when one of them may be
-- looked at again). Until the next count rooms only fill up, so a full room stays full.
-- Test 103, Louisville: every newcomer went through all rooms of 12-48 full houses again, twice.
local fullHouses = { {}, {} }
roomCounts = function()
    local now = getTimestampMs()
    if now - occupancyAt < Nests.OCCUPANCY_MS then return occupancy end
    occupancy, occupancyAt = {}, now
    fullHouses = { {}, {} }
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
-- stack (last resort, test 38): a square that already holds sleepers counts too, up to STACK_MAX on it.
-- Rosewood: ~2000 zombies loaded around the prison road, the loaded rooms near held ~650 one per tile,
-- the rest (1100+) stood asleep in the yard all morning. Indoors and out of sight nobody sees a pile.
Nests.STACK_MAX = 4
Nests.PACKED_AREA_MS = 3000     -- after a search ended packing, its AREA block packs at once this long
local packedAreas = {}          -- "bx:by" -> until (ms)
-- With the reserve on: an AREA block where a search found every room near full (not "not loaded yet")
-- sends the next zombies from it straight to the reserve for this long, without searching again. Test 57,
-- the Louisville gate: every room within 120 tiles full, each newcomer searched all rings first (~2-3 ms),
-- Brain ran out of its budget, hundreds waited their turn and came into sight of the car before it.
-- Rooms not loaded yet among them: the same answer (Nests.lastUnloadedOnly, Brain may wait), for less time.
Nests.FULL_AREA_MS = 5000
Nests.FULL_AREA_UNLOADED_MS = 2000
local fullAreas = {}            -- "bx:by" -> { untilMs, unloaded }
local function stackable(sq)
    if not sq:isFree(false) then return false end
    local list = sq:getMovingObjects()
    local n = list and list:size() or 0
    if n >= Nests.STACK_MAX then return false end
    for i = 0, n - 1 do
        local o = list:get(i)
        if not instanceof(o, "IsoZombie") or not o:isUseless() then return false end
    end
    return true
end

-- A room with no loaded square in the first UNLOADED_LOOKS picks counts as not loaded (tried again in
-- UNLOADED_ROOM_MS). Test 104: near big buildings not loaded yet one search asked for thousands of squares, 14-30 ms.
Nests.UNLOADED_LOOKS = 4
local function freeSquareIn(room, stack)
    local rects = room:getRects()
    local n = rects and rects:size() or 0
    if n == 0 then return nil, "unloaded" end
    local cell, z = getCell(), room:getZ()
    local loaded = false
    for i = 1, 16 do
        if i > Nests.UNLOADED_LOOKS and not loaded then break end
        local r = rects:get(ZombRand(n))
        local sq = cell:getGridSquare(r:getX() + ZombRand(math.max(1, r:getW())), r:getY() + ZombRand(math.max(1, r:getH())), z)
        if sq then
            loaded = true
            if sq:getBuilding() and sq:getRoom() and not H.openSky(sq) then
                if H.emptySquare(sq) then return sq end
                if stack and stackable(sq) then return sq, nil, true end
            end
        end
    end
    return nil, loaded and "blocked" or "unloaded"
end

-- A room with no way in or out: no door, window, window frame, low fence, opening or stairs on its
-- edge (pillars, voids between walls, sealed spaces; the maps often call them "empty"). Test 43 put
-- 166 zombies into such rooms; the tester saw one inside a solid pillar. They are never nests.
-- Cached: open for good, sealed for SEALED_MS (a player may break a wall). nil while not loaded.
-- A room of an upper floor that is all roof or balcony (H.openSky) is no nest either and is kept here too.
Nests.SEALED_MS = 10 * 60 * 1000
local sealedRooms = {}          -- RoomDef id -> { open = bool, untilMs }
local SIDES = { { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 } }

-- Is every tile of this room open to the sky? false at the first covered one (nearly always the first
-- looked at); nil while some of it may not be loaded.
local function roofless(room, rects, n)
    local z = room:getZ()
    if z <= 0 then return false end
    local cell, missing = getCell(), false
    for i = 0, n - 1 do
        local r = rects:get(i)
        for x = r:getX(), r:getX() + math.max(1, r:getW()) - 1 do
            for y = r:getY(), r:getY() + math.max(1, r:getH()) - 1 do
                local sq = cell:getGridSquare(x, y, z)
                if not sq then missing = true
                elseif not H.openSky(sq) then return false end
            end
        end
    end
    if missing then return nil end
    return true
end

function Nests.roomSealed(room)
    local key = room:getIDString()
    local c = sealedRooms[key]
    local now = getTimestampMs()
    if c and (c.open or now < c.untilMs) then return not c.open end
    local rects = room:getRects()
    local n = rects and rects:size() or 0
    if n == 0 then return nil end
    local bare = roofless(room, rects, n)
    if bare == nil then return nil end
    if bare then
        sealedRooms[key] = { open = false, untilMs = now + Nests.SEALED_MS }
        Nests.stats.sealed = (Nests.stats.sealed or 0) + 1
        H.debug("nest", string.format("room '%s' (%s) is open to the sky (a roof or a balcony): never a nest", tostring(room:getName()), key))
        return true
    end
    local cell, z = getCell(), room:getZ()
    for i = 0, n - 1 do
        local r = rects:get(i)
        local x1, y1 = r:getX(), r:getY()
        local x2, y2 = x1 + math.max(1, r:getW()) - 1, y1 + math.max(1, r:getH()) - 1
        for x = x1, x2 do
            for y = y1, y2 do
                if x == x1 or x == x2 or y == y1 or y == y2 then
                    local sq = cell:getGridSquare(x, y, z)
                    if not sq then return nil end           -- not loaded: unknown, not cached
                    if sq:HasStairs() then
                        sealedRooms[key] = { open = true }
                        return false
                    end
                    local own = sq:getRoom()
                    for _, d in ipairs(SIDES) do
                        local nb = cell:getGridSquare(x + d[1], y + d[2], z)
                        if nb and nb:getRoom() ~= own and (not sq:isBlockedTo(nb) or sq:getDoorTo(nb)
                            or sq:getWindowTo(nb) or sq:getWindowFrameTo(nb) or sq:getHoppableTo(nb)) then
                            sealedRooms[key] = { open = true }
                            return false
                        end
                    end
                end
            end
        end
    end
    sealedRooms[key] = { open = false, untilMs = now + Nests.SEALED_MS }
    Nests.stats.sealed = (Nests.stats.sealed or 0) + 1
    H.debug("nest", string.format("room '%s' (%s) has no way in or out: never a nest", tostring(room:getName()), key))
    return true
end

-- Dark places first (the author's idea, done 2027-01-02): of the rooms of one building a zombie moved unseen
-- gets a basement first, then a room with no window to the outside, then a small one with a single window
-- (test 111: 6 of 7 bathrooms in houses have one), then any other. Which building it gets
-- does not change, nor do the norms. Walkers take basements first only (walkSpot): inner rooms with no window
-- are mostly behind closed doors, where they got stuck (test 88).
Nests.DARK_FIRST = true
Nests.LIGHT_LOOKS = 4           -- of the PLACE_ROOMS looks in a building this many are kept for its other rooms
Nests.DARK_SQUARES = 300        -- edge squares looked at for windows per DARK_WINDOW_MS, then "not known yet"
Nests.DARK_WINDOW_MS = 20
Nests.DIM_AREA = 20             -- "small": at most this many tiles
local darkRooms = setmetatable({}, { __mode = "k" })    -- RoomDef -> 3 a basement, 2 no window, 1 small with one window, 0 light, < 0: ask again at -ms
local darkSpent, darkAt = 0, 0
local darkShort = false         -- a room was left unknown because DARK_SQUARES ran out

-- The window or window frame between two squares side by side. Exact: a corner square may have one on one side only.
local function windowBetween(sq, nb)
    return sq:getWindowTo(nb) or sq:getWindowFrameTo(nb) or sq:getWindowThumpableTo(nb)
end

-- 2 if no window, empty window frame or gap in the wall leads outside from this room (a door does not count),
-- 1 if a single window does and the room is small, else 0; nil while some of it is not loaded.
local function windowless(room)
    local rects = room:getRects()
    local n = rects and rects:size() or 0
    if n == 0 then return nil end
    local cell, z = getCell(), room:getZ()
    local windows, most = 0, (room:getArea() or 0) <= Nests.DIM_AREA and 1 or 0
    for i = 0, n - 1 do
        local r = rects:get(i)
        local x1, y1 = r:getX(), r:getY()
        local x2, y2 = x1 + math.max(1, r:getW()) - 1, y1 + math.max(1, r:getH()) - 1
        for x = x1, x2 do
            -- the first and last row whole, of the rows between only both ends
            local step = (x == x1 or x == x2) and 1 or math.max(1, y2 - y1)
            for y = y1, y2, step do
                local sq = cell:getGridSquare(x, y, z)
                if not sq then return nil end
                darkSpent = darkSpent + 1
                local window = sq:hasWindowOrWindowFrame()      -- on its north or west edge
                local inAir = false                             -- its window counted without knowing the side
                for _, d in ipairs(SIDES) do
                    local nx, ny = x + d[1], y + d[2]
                    if nx < x1 or nx > x2 or ny < y1 or ny > y2 then
                        local nb = cell:getGridSquare(nx, ny, z)
                        local northWest = d[1] + d[2] < 0
                        if not nb then
                            -- thin air beside an upper floor has no square; else not loaded
                            if z == 0 or not cell:getGridSquare(nx, ny, 0) then return nil end
                            if window and northWest and not inAir then windows, inAir = windows + 1, true end
                        elseif not nb:getRoom() then
                            if (northWest and window or not northWest and nb:hasWindowOrWindowFrame()) and windowBetween(sq, nb) then
                                windows = windows + 1
                            elseif not sq:isBlockedTo(nb) and not sq:getDoorTo(nb) then
                                return 0
                            end
                        end
                        if windows > most then return 0 end
                    end
                end
            end
        end
    end
    return 2 - windows
end

-- 3 a basement, 2 a room with no window, 1 a small one with a single window, 0 any other, nil: not known yet.
function Nests.darkness(room)
    local v = darkRooms[room]
    if v and v >= 0 then return v end
    local now = getTimestampMs()
    if v and now < -v then return nil end
    if room:getZ() < 0 then
        darkRooms[room] = 3
        return 3
    end
    if now - darkAt >= Nests.DARK_WINDOW_MS then darkSpent, darkAt = 0, now end
    if darkSpent >= Nests.DARK_SQUARES then
        darkShort = true
        return nil
    end
    v = windowless(room)
    darkRooms[room] = v or -(now + Nests.UNLOADED_ROOM_MS)
    if v == 2 then Nests.stats.darkRooms = (Nests.stats.darkRooms or 0) + 1 end
    return v
end

-- The same rooms in the same order, but the darkest first (Nests.darkness). Field dark: how many are not light.
local function darkFirst(order)
    if not Nests.DARK_FIRST then return order end
    local by = { [0] = {}, {}, {}, {} }
    for _, room in ipairs(order) do
        local list = by[Nests.darkness(room) or 0]
        list[#list + 1] = room
    end
    local out = {}
    for v = 3, 0, -1 do
        if v == 0 then out.dark = #out end
        for _, room in ipairs(by[v]) do out[#out + 1] = room end
    end
    return out
end

-- Counts a zombie moved into this room; what to add to the room's name in the log.
local function notePlaced(room)
    local st, v = Nests.stats, Nests.darkness(room)
    st.placed = (st.placed or 0) + 1
    if v == 3 then
        st.placedBelow = (st.placedBelow or 0) + 1
        return " (basement)"
    elseif v == 2 then
        st.placedDark = (st.placedDark or 0) + 1
        return " (no windows)"
    elseif v == 1 then
        st.placedDim = (st.placedDim or 0) + 1
        return " (one window)"
    end
    return ""
end

-- Zombies a room of a big hive holds (Hives.lua); nil for any other room, or with BigHives off.
local function hiveCapacity(room, key)
    if not Hives.enabled() then return nil end
    local cap = hiveCapacities[key]
    if cap == nil then
        local def = room:getBuilding()
        cap = def and Hives.info(def) and math.max(1, math.floor((room:getArea() or 0) / Hives.TILES_PER_ZOMBIE)) or false
        hiveCapacities[key] = cap
    end
    return cap or nil
end

function Nests.roomCapacity(room)
    local key = room:getIDString()
    local hive = hiveCapacity(room, key)
    if hive then return hive end
    local cap = capacities[key]
    if not cap then
        cap = math.max(1, math.floor((room:getArea() or 0) / Nests.TILES_PER_ZOMBIE))
        capacities[key] = cap
    end
    return cap
end

-- Refill of cleared buildings (Refill.lua) -----------------------------------------------------------

-- A building's key that stays the same across saves and game restarts (BuildingDef ids are made at
-- load): the corner of its first room's first rectangle, which is inside the building.
local buildingKeys = setmetatable({}, { __mode = "k" })
function Nests.buildingKey(def)
    local k = buildingKeys[def]
    if k then return k end
    local rooms = def:getRooms()
    local room = rooms and rooms:size() > 0 and rooms:get(0) or nil
    local rects = room and room:getRects()
    if not rects or rects:size() == 0 then return nil end
    local r = rects:get(0)
    k = r:getX() .. "," .. r:getY() .. "," .. room:getZ()
    buildingKeys[def] = k
    return k
end

-- Zombies in a building now and its norm (room capacities without overfill; rooms with no way in left
-- out). nil when a room of it is not loaded (the count would be short).
function Nests.buildingCount(def)
    local counts = roomCounts()
    local cell = getCell()
    local rooms = def:getRooms()
    local now, norm = 0, 0
    for i = 0, rooms:size() - 1 do
        local room = rooms:get(i)
        local rects = room:getRects()
        if not rects or rects:size() == 0 then return nil end
        local r = rects:get(0)
        if not cell:getGridSquare(r:getX(), r:getY(), room:getZ()) then return nil end
        now = now + (counts[room:getIDString()] or 0)
        if not Nests.roomSealed(room) then norm = norm + Nests.roomCapacity(room) end
    end
    return now, norm
end

-- Nobody sees this square inside a building now (refill). Not H.hidden: that one counts everything on a
-- player's screen and every square a player has ever seen (isSeen is the game's map memory, drawn dimmed),
-- so a house cleared by the player never counted as unseen. Test 62: two of three cleared houses 33 tiles
-- from the player, inside closed walls, got "no free square nobody sees". Here: no player within NEAR or
-- inside this building, no local player has a line of sight to it now (isCanSee / isCouldSee), no remote
-- player (MP) within FAR.
local function refillUnseen(sq, def)
    local x, y = sq:getX() + 0.5, sq:getY() + 0.5
    local near2, far2 = H.SIGHT.NEAR * H.SIGHT.NEAR, H.SIGHT.FAR * H.SIGHT.FAR
    for _, p in ipairs(H.players()) do
        local dx, dy = p:getX() - x, p:getY() - y
        local d2 = dx * dx + dy * dy
        if d2 < near2 then return false end
        local psq = p:getCurrentSquare()
        local pb = psq and psq:getBuilding()
        if pb and pb:getDef() == def then return false end
        if p:isLocalPlayer() then
            local i = p:getPlayerNum()
            if sq:isCanSee(i) or sq:isCouldSee(i) then return false end
        elseif d2 < far2 then
            return false
        end
    end
    return true
end

-- A square in this building for a zombie from the reserve: a room under its norm (added: zombies put in
-- by this refill, not counted yet), an empty floor square nobody sees, no player near, not refused.
-- Returns the square and the room's key, or nil.
-- Every floor square of the room is looked at (from a random one on), not 16 random picks as for a nest:
-- refill is rare, and test 63 left a 3-zombie house with 1 when the picks in its hall all hit furniture.
-- Returns the square, or nil and why ("full", "no empty square", "in sight", "refused", "not loaded").
Nests.REFILL_SQUARES_MAX = 400
local function refillSquareIn(room, def)
    local rects = room:getRects()
    local n = rects and rects:size() or 0
    if n == 0 then return nil, "not loaded" end
    local cell, z = getCell(), room:getZ()
    local why, looked = "not loaded", 0
    local r0 = ZombRand(n)
    for ri = 0, n - 1 do
        local r = rects:get((r0 + ri) % n)
        local w, h = math.max(1, r:getW()), math.max(1, r:getH())
        local total = w * h
        local s0 = ZombRand(total)
        for si = 0, total - 1 do
            local s = (s0 + si) % total
            local sq = cell:getGridSquare(r:getX() + s % w, r:getY() + math.floor(s / w), z)
            if sq and sq:getRoom() then
                if why == "not loaded" then why = "no empty square" end
                if H.emptySquare(sq) and not H.openSky(sq) then
                    if not refillUnseen(sq, def) then
                        why = "in sight"
                    elseif not placeAllowed(sq) then
                        why = "refused by another mod"
                    else
                        return sq
                    end
                end
            end
            looked = looked + 1
            if looked >= Nests.REFILL_SQUARES_MAX then return nil, why end
        end
    end
    return nil, why
end

-- Returns the square and the room's key, or nil and what each room said (for the log).
function Nests.refillSpot(def, added)
    -- a building another mod took out (API.addNestFilter) is not refilled either (2026-12-18: refill skipped
    -- the filter, so a Bandits stronghold could have been refilled)
    if not Bus.allow("NestFilter", def) then return nil, "refused by another mod" end
    local counts = roomCounts()
    local rooms = def:getRooms()
    local n = rooms:size()
    if n == 0 then return nil, "no rooms" end
    local start = ZombRand(n)
    local said, order = {}, {}
    for k = 0, n - 1 do order[#order + 1] = rooms:get((start + k) % n) end
    for _, room in ipairs(darkFirst(order)) do
        local key = room:getIDString()
        local have, cap = (counts[key] or 0) + (added[key] or 0), Nests.roomCapacity(room)
        local why
        if Nests.roomSealed(room) then
            why = "no way in"
        elseif have >= cap then
            why = string.format("full %d/%d", have, cap)
        else
            local sq
            sq, why = refillSquareIn(room, def)
            if sq then return sq, key end
        end
        said[#said + 1] = tostring(room:getName()) .. ": " .. tostring(why)
    end
    return nil, table.concat(said, ", ")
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

-- The rooms of a building to try for a zombie at x, y, in order. Few rooms: all, from a random one.
-- Many rooms: the nearest ROOM_SCAN. Test 37: Rosewood prison is one building 354 x 235 tiles; random
-- rooms of it were mostly not loaded ("not loaded 16" of 16) and hundreds of sleepers waited in the yard
-- while the cells next to them were loaded. Cached per building and 10-tile area for ROOM_ORDER_MS.
-- Dark rooms among them first (darkFirst).
-- Also returns what fullHouses knows this list by: the building's id for all its rooms, else the cached order.
Nests.ROOM_SCAN = 48
Nests.ROOM_ORDER_MS = 5000
Nests.DARK_RETRY_MS = 300
local roomOrders, roomOrderCount = {}, 0
local function roomsFor(def, x, y)
    local rooms = def:getRooms()
    local n = rooms and rooms:size() or 0
    if n == 0 then return {}, defKey(def) end
    local order = {}
    if n <= Nests.PLACE_ROOMS * 2 then
        local start = ZombRand(n)
        for k = 0, n - 1 do order[#order + 1] = rooms:get((start + k) % n) end
        return darkFirst(order), defKey(def)
    end
    local key = defKey(def) .. ":" .. math.floor(x / 10) .. ":" .. math.floor(y / 10)
    local now = getTimestampMs()
    local c = roomOrders[key]
    if c and now - c.ms < Nests.ROOM_ORDER_MS then return c.order, c end
    local all = {}
    for k = 0, n - 1 do
        local room = rooms:get(k)
        local dx = (x < room:getX() and room:getX() - x) or (x > room:getX2() and x - room:getX2()) or 0
        local dy = (y < room:getY() and room:getY() - y) or (y > room:getY2() and y - room:getY2()) or 0
        all[#all + 1] = { room = room, d = dx * dx + dy * dy + ZombRand(4) }
    end
    table.sort(all, function(a, b) return a.d < b.d end)
    for k = 1, math.min(Nests.ROOM_SCAN, #all) do order[k] = all[k].room end
    darkShort = false
    order = darkFirst(order)
    roomOrderCount = roomOrderCount + 1
    if roomOrderCount > 500 then roomOrders, roomOrderCount = {}, 0 end
    -- not every room looked at for windows yet: made again soon
    c = { ms = darkShort and now - Nests.ROOM_ORDER_MS + Nests.DARK_RETRY_MS or now, order = order }
    roomOrders[key] = c
    return order, c
end

-- Big hives (Hives.lua): a free square nobody sees in a hive near (x, y), up to the hive's norm. Any room of
-- it, not the ones nearest to the zombie: a crowd drawn from one side spreads over the whole building.
-- Returns x, y, z, def, room name, square; or nil.
local hiveRooms = {}            -- building id -> { { room, key, name, x, y, z } }
local hiveBusy = {}             -- building id -> until (ms): no room found in it a moment ago
local function roomsOfHive(def)
    local key = defKey(def)
    local list = hiveRooms[key]
    if not list then
        list = {}
        local rooms = def:getRooms()
        for i = 0, rooms:size() - 1 do
            local room = rooms:get(i)
            local rects = room:getRects()
            local r = rects and rects:size() > 0 and rects:get(0)
            if r then
                list[#list + 1] = { room = room, key = room:getIDString(), name = tostring(room:getName()),
                    x = r:getX(), y = r:getY(), z = room:getZ() }
            end
        end
        hiveRooms[key] = list
    end
    return list
end

-- Zombies in the loaded rooms of a hive, counted anew every COUNT_MS (a prison has 478 rooms).
local hiveInside = {}           -- building id -> { n, at }
local function insideHive(def, hkey, counts, now)
    local c = hiveInside[hkey]
    if not c or now - c.at >= Hives.COUNT_MS then
        local n = 0
        for _, e in ipairs(roomsOfHive(def)) do n = n + (counts[e.key] or 0) end
        c = { n = n, at = now }
        hiveInside[hkey] = c
    end
    return c
end

-- A room of a hive below its norm with a free square for which ok(square); from a random room on, at most
-- maxLooks rooms looked at. dark: only basements and rooms with no window. Returns the room's entry, the square.
local hiveNoDark = {}           -- building id -> until (ms): no dark room found in it a moment ago
local function hiveRoom(rooms, ok, now, maxLooks, dark)
    local counts, cell = roomCounts(), getCell()
    local n, looks = #rooms, 0
    local start = n > 0 and ZombRand(n) or 0
    for k = 0, n - 1 do
        if looks >= maxLooks then break end
        local e = rooms[(start + k) % n + 1]
        local bad = badRooms[e.key]
        -- a room not loaded or with no way in costs no look: at the edge of the loaded area most of a
        -- prison is not loaded, the few rooms that are must be found
        if (counts[e.key] or 0) < Nests.roomCapacity(e.room) and not (bad and now < bad.untilMs)
            and cell:getGridSquare(e.x, e.y, e.z) and (not dark or (Nests.darkness(e.room) or 0) >= 2) then
            local sealed = Nests.roomSealed(e.room)
            if not sealed then
                looks = looks + 1
                local sq, why = freeSquareIn(e.room)
                if not sq then
                    local blocked = why == "blocked"
                    badRooms[e.key] = { untilMs = now + (blocked and Nests.BAD_ROOM_MS or Nests.UNLOADED_ROOM_MS),
                        why = blocked and "blocked" or "unloaded" }
                elseif sealed == false and ok(sq) and placeAllowed(sq) then
                    counts[e.key] = (counts[e.key] or 0) + 1
                    return e, sq
                end
            end
        end
    end
    return nil
end

local function hiveSpot(x, y, ok)
    if not Hives.enabled() or ZombRand(100) >= Hives.SHARE then return nil end
    local now = getTimestampMs()
    for _, h in ipairs(Hives.near(x, y)) do
        local def = h.def
        local hkey = defKey(def)
        if now < (hiveBusy[hkey] or 0) then
            -- full, not loaded or in sight a moment ago
        elseif not Hives.draws(def) or not Bus.allow("NestFilter", def) then
            Hives.stats.quiet = Hives.stats.quiet + 1
            hiveBusy[hkey] = now + Hives.FULL_MS
        elseif insideHive(def, hkey, roomCounts(), now).n >= Hives.MAX_DRAWN then
            Hives.stats.enough = Hives.stats.enough + 1
            hiveBusy[hkey] = now + Hives.FULL_MS
        else
            local rooms = roomsOfHive(def)
            local e, sq
            if Nests.DARK_FIRST and now >= (hiveNoDark[hkey] or 0) then
                darkShort = false
                e, sq = hiveRoom(rooms, ok, now, Nests.PLACE_ROOMS - Nests.LIGHT_LOOKS, true)
                if not e and not darkShort then hiveNoDark[hkey] = now + Nests.OCCUPANCY_MS end
            end
            if not e then e, sq = hiveRoom(rooms, ok, now, Nests.PLACE_ROOMS, false) end
            if e then
                hiveInside[hkey].n = hiveInside[hkey].n + 1
                Hives.stats.placed = Hives.stats.placed + 1
                return sq:getX(), sq:getY(), sq:getZ(), def,
                    string.format("%s%s (big hive: %s, %.0f tiles away)", e.name, notePlaced(e.room), h.kind, h.d), sq
            end
            Hives.stats.full = Hives.stats.full + 1
            hiveBusy[hkey] = now + Hives.FULL_MS
        end
    end
    return nil
end

-- Zombies in the loaded rooms of a hive, its norm (all rooms with a way in, as far as known), rooms not loaded.
function Nests.hiveCount(def)
    local counts, cell = roomCounts(), getCell()
    local inside, norm, unloaded = 0, 0, 0
    for _, e in ipairs(roomsOfHive(def)) do
        inside = inside + (counts[e.key] or 0)
        local c = sealedRooms[e.key]
        if not c or c.open then norm = norm + Nests.roomCapacity(e.room) end
        if not cell:getGridSquare(e.x, e.y, e.z) then unloaded = unloaded + 1 end
    end
    return inside, norm, unloaded
end

-- A basement that is a building of its own (hasGround) right before the house above it; the rest as it was.
local houseOver = setmetatable({}, { __mode = "k" })    -- BuildingDef -> the house over this basement, or false
local function houseOf(def)
    local house = houseOver[def]
    if house == nil then
        house = false
        local rooms = def:getRooms()
        if rooms:size() > 0 and rooms:get(0):getZ() < 0 and not hasGround(def) then
            for _, d in ipairs(defsAround(def:getX(), def:getY(), Nests.SEARCH_RADIUS)) do
                if d ~= def and overlap(d, def) and hasGround(d) then house = d break end
            end
        end
        houseOver[def] = house
    end
    return house
end
local function basementsFirst(near)
    if not Nests.DARK_FIRST then return near end
    local listed, below = {}, nil
    for _, e in ipairs(near) do listed[e.def] = true end
    for _, e in ipairs(near) do
        local house = houseOf(e.def)
        if house and listed[house] then
            below = below or {}
            below[house] = below[house] or {}
            table.insert(below[house], e)
        end
    end
    if not below then return near end
    local out = {}
    for _, e in ipairs(near) do
        local house = houseOf(e.def)
        if not (house and listed[house]) then
            for _, b in ipairs(below[e.def] or {}) do out[#out + 1] = b end
            out[#out + 1] = e
        end
    end
    return out
end

local roomSpotIn
-- Returns x, y, z, BuildingDef (nil for a provided spot outside buildings), name, square, provider owner.
-- mayPack: the caller allows packing (OVERFILL passed, tiles shared) when every loaded room is taken
-- but some rooms near are still not loaded. Test 40: at game start all but one room within 120 tiles
-- were not loaded yet, 96 zombies were packed 4 to a tile into one 24-tile theatre kitchen. Brain does
-- not allow it in the start grace (the world is still loading). Rooms all loaded and full: packs anyway.
function Nests.roomSpot(x, y, ok, z, mayPack)
    if #Nests.providers > 0 then
        local sq, owner, name = providedSpot(x, y, math.floor(z or 0), ok)
        if sq then
            local b = sq:getBuilding()
            return sq:getX(), sq:getY(), sq:getZ(), b and b:getDef() or nil,
                tostring(name or "nest") .. " (from " .. owner .. ")", sq, owner
        end
    end
    -- set by roomSpotIn: true when some rooms tried are not loaded yet (the zombie is at the edge of the
    -- loaded area; Brain then tries again soon). Test 35: 90 of 106 not loaded and 13 full counted as "no
    -- room" and waited 3 s on the street, in sight of the car by then
    Nests.lastUnloadedOnly = nil
    -- an area where the last searches ended packing: pack straight away for a while (test 39: 1231 moves
    -- went through every ring first, 5-10 ms each, while hundreds of newcomers waited for their turn)
    local akey = math.floor(x / Nests.AREA) .. ":" .. math.floor(y / Nests.AREA)
    local tx, ty, tz, def, name, sq
    -- With the reserve on (Hibernate) nothing is packed: rooms take their capacity times OVERFILL, the
    -- rest leave the world until dusk (the tester, 2026-12-13: "normal plus overfill x3, no packing").
    local reserve = H.Hibernate ~= nil and H.Hibernate.enabled()
    local full = reserve and fullAreas[akey]
    if full and full.untilMs > getTimestampMs() then
        Nests.stats.fullFast = (Nests.stats.fullFast or 0) + 1
        Nests.lastUnloadedOnly = full.unloaded
        return nil, "every room near was full at the last search from this area (a moment ago"
            .. (full.unloaded and ", some not loaded yet)" or ")")
    end
    if not reserve and (packedAreas[akey] or 0) > getTimestampMs() then
        tx, ty, tz, def, name, sq = roomSpotIn(x, y, ok, Nests.PLACE_RADIUS_RURAL, 1, true)
        if tx then
            Nests.stats.packedFast = (Nests.stats.packedFast or 0) + 1
            return tx, ty, tz, def, name, sq
        end
        packedAreas[akey] = nil
    end
    -- a big hive draws its share first (sandbox BigHives)
    tx, ty, tz, def, name, sq = hiveSpot(x, y, ok)
    if tx then return tx, ty, tz, def, name, sq end
    tx, ty, tz, def, name, sq = roomSpotIn(x, y, ok, Nests.PLACE_RADIUS)
    if tx then return tx, ty, tz, def, name, sq end
    local text = "within " .. Nests.PLACE_RADIUS .. ": " .. tostring(ty)
    local seen
    tx, ty, tz, def, name, sq = roomSpotIn(x, y, ok, Nests.PLACE_RADIUS_FAR)
    if tx then return tx, ty, tz, def, name, sq end
    text, seen = text .. "; within " .. Nests.PLACE_RADIUS_FAR .. ": " .. tostring(ty), tz
    -- Farther: a zombie never waits on the street in daytime while some loaded room within
    -- PLACE_RADIUS_RURAL is free (the tester: "morning and day, nobody outside"). Test 36: at Rosewood
    -- prison the nearest 12 buildings were not loaded yet, hundreds waited in the yard; the buildings
    -- behind the car were loaded and had room. With fewer than PLACE_BUILDINGS within the far ring the
    -- wider ring starts at the nearest (country roads, test 21), else past the ones already tried.
    local first = seen < Nests.PLACE_BUILDINGS and 1 or (Nests.PLACE_BUILDINGS + 1)
    for _ = 1, Nests.FAR_BATCHES do
        tx, ty, tz, def, name, sq = roomSpotIn(x, y, ok, Nests.PLACE_RADIUS_RURAL, first)
        if tx then
            return tx, ty, tz, def, name .. " (searched up to " .. Nests.PLACE_RADIUS_RURAL .. " tiles"
                .. (first > 1 and (", past the nearest " .. (first - 1) .. " buildings") or "") .. ")", sq
        end
        text = text .. "; within " .. Nests.PLACE_RADIUS_RURAL .. (first > 1 and (" from building " .. first) or "")
            .. ": " .. tostring(ty)
        first = first + Nests.PLACE_BUILDINGS
        if (tz or 0) < first then break end     -- no more buildings
    end
    -- Last resort: every loaded room near is at OVERFILL times its capacity or has no empty tile. Pack
    -- the nearest one anyway, out of sight, sleepers sharing tiles (STACK_MAX): a crowded room is
    -- invisible, a crowd in the street is not.
    if Nests.lastUnloadedOnly and not mayPack then
        return nil, text .. "; not packing yet: some rooms near are not loaded"
    end
    if reserve then
        local unloaded = Nests.lastUnloadedOnly == true
        fullAreas[akey] = { unloaded = unloaded,
            untilMs = getTimestampMs() + (unloaded and Nests.FULL_AREA_UNLOADED_MS or Nests.FULL_AREA_MS) }
        return nil, text .. "; no packing (the reserve takes the rest)"
    end
    tx, ty, tz, def, name, sq = roomSpotIn(x, y, ok, Nests.PLACE_RADIUS_RURAL, 1, true)
    if tx then
        packedAreas[akey] = getTimestampMs() + Nests.PACKED_AREA_MS
        return tx, ty, tz, def, name, sq
    end
    text = text .. "; packed within " .. Nests.PLACE_RADIUS_RURAL .. ": " .. tostring(ty)
    return nil, text
end

roomSpotIn = function(x, y, ok, r, first, packed)
    first = first or 1
    Nests.notePlayerHomes()
    -- the farther batches of one search ask for the same ring again: sort it once
    local near, filtered
    local lq = Nests.lastQuery
    if lq and lq.x == x and lq.y == y and lq.r == r and getTimestampMs() - lq.ms < 100 then
        near, filtered = lq.near, lq.filtered
    else
        near, filtered = buildingsNear(x, y, r)
        near = basementsFirst(near)
        Nests.lastQuery = { x = x, y = y, r = r, ms = getTimestampMs(), near = near, filtered = filtered }
    end
    local list, skipped = {}, 0
    for _, e in ipairs(near) do
        if Nests.isPlayerHome(e.def) then skipped = skipped + 1 else list[#list + 1] = e end
    end
    if #list == 0 then
        return nil, "no building within " .. r .. " tiles" .. (skipped > 0 and " (except players' homes)" or "")
            .. (filtered > 0 and (" (" .. filtered .. " refused by another mod)") or ""), 0
    end
    local last = math.min(first + Nests.PLACE_BUILDINGS - 1, #list)
    if first > last then return nil, "no more buildings within " .. r .. " tiles", #list end
    local counts = roomCounts()
    local now = getTimestampMs()
    local tried, unloaded, blocked, full, seen, refused, sealed = 0, 0, 0, 0, 0, 0, 0
    for pass = 1, 2 do
        for i = first, last do
            -- a big hive holds more per room, so it is overfilled less: as crowded as any house at most
            local limit = pass == 1 and 1 or (packed and math.huge or Hives.is(list[i].def) and Hives.OVERFILL or Nests.OVERFILL)
            local known = not (packed and pass == 2) and fullHouses[pass] or nil
            local house = known and known[defKey(list[i].def)]
            local order, mark
            if not house then
                order, mark = roomsFor(list[i].def, x, y)
                house = known and known[mark]
            end
            if house and now >= house.untilMs then house = nil end
            if house then
                full, sealed, blocked, unloaded = full + house.full, sealed + house.sealed, blocked + house.blocked, unloaded + house.unloaded
                tried = tried + house.full + house.sealed + house.blocked + house.unloaded
                Nests.stats.badRoomSkips = Nests.stats.badRoomSkips + house.blocked
                Nests.stats.houseSkips = (Nests.stats.houseSkips or 0) + 1
                order = {}
            elseif not order then
                order, mark = roomsFor(list[i].def, x, y)
            end
            local fullHere, sealedHere, blockedHere, unloadedHere, untilMs = 0, 0, 0, 0, math.huge
            -- only a look at a free square counts against PLACE_ROOMS: full rooms and rooms known to be
            -- not loaded are skipped for free, so a big building offers its nearest rooms with space
            local looks = 0
            -- dark rooms come first but leave some looks for the others (all in sight: no endless tries)
            local dark = order.dark or 0
            local darkMax = Nests.PLACE_ROOMS - math.min(Nests.LIGHT_LOOKS, #order - dark)
            for k = 1, #order do
                if looks >= Nests.PLACE_ROOMS then break end
                local room = order[k]
                local key = room:getIDString()
                tried = tried + 1
                if k <= dark and looks >= darkMax then
                    tried = tried - 1
                elseif (counts[key] or 0) >= Nests.roomCapacity(room) * limit then
                    full = full + 1
                    fullHere = fullHere + 1
                elseif sealedRooms[key] and not sealedRooms[key].open and now < sealedRooms[key].untilMs then
                    sealed = sealed + 1
                    sealedHere, untilMs = sealedHere + 1, math.min(untilMs, sealedRooms[key].untilMs)
                elseif badRooms[key] and now < badRooms[key].untilMs
                    and not (packed and pass == 2 and badRooms[key].why == "blocked") then
                    -- (a room with no empty tile is still tried when packing: its tiles may be shared)
                    -- skipped for the reason it failed last time (test 21: rooms not loaded yet were
                    -- reported to the next zombies as "no free square")
                    untilMs = math.min(untilMs, badRooms[key].untilMs)
                    if badRooms[key].why == "blocked" then
                        blocked, blockedHere = blocked + 1, blockedHere + 1
                        Nests.stats.badRoomSkips = Nests.stats.badRoomSkips + 1
                    else
                        unloaded, unloadedHere = unloaded + 1, unloadedHere + 1
                    end
                else
                    looks = looks + 1
                    local sq, why, stacked = freeSquareIn(room, packed and pass == 2)
                    if not sq then
                        local blockedNow = why == "blocked"
                        badRooms[key] = { untilMs = now + (blockedNow and Nests.BAD_ROOM_MS or Nests.UNLOADED_ROOM_MS),
                            why = blockedNow and "blocked" or "unloaded" }
                        if why == "blocked" then blocked = blocked + 1 else unloaded = unloaded + 1 end
                    elseif Nests.roomSealed(room) then
                        sealed = sealed + 1
                    elseif not ok(sq) then
                        seen = seen + 1
                    elseif not placeAllowed(sq) then
                        refused = refused + 1
                    else
                        counts[key] = (counts[key] or 0) + 1
                        return sq:getX(), sq:getY(), sq:getZ(), list[i].def, room:getName() .. notePlaced(room)
                            .. (pass == 2 and (packed and (stacked and " (packed, sharing a tile)" or " (packed, last resort)")
                                or " (overfilled)") or ""), sq
                    end
                end
            end
            if known and not house and looks == 0 then
                known[mark] = { full = fullHere, sealed = sealedHere, blocked = blockedHere, unloaded = unloadedHere, untilMs = untilMs }
            end
        end
    end
    if unloaded > 0 then Nests.lastUnloadedOnly = true
    elseif Nests.lastUnloadedOnly == nil and blocked + full + seen + refused > 0 then Nests.lastUnloadedOnly = false end
    return nil, string.format("%d buildings, %d room tries: not loaded %d, no free square %d, full %d, in sight %d, refused by another mod %d, no way in %d",
        last - first + 1, tried, unloaded, blocked, full, seen, refused, sealed), #list
end

-- A free unseen square in this very room: the one a walk was heading for (Zombies.placeInNest). Returns the
-- same as roomSpot; nil when it is overfilled, not loaded, in sight, sealed or a player's home by now.
function Nests.spotInRoom(room, ok)
    Nests.notePlayerHomes()
    local def, key = room:getBuilding(), room:getIDString()
    if not def or Nests.isPlayerHome(def) or not Bus.allow("NestFilter", def) then return nil end
    local counts = roomCounts()
    if (counts[key] or 0) >= Nests.roomCapacity(room) * (Hives.is(def) and Hives.OVERFILL or Nests.OVERFILL) then return nil end
    local sq = freeSquareIn(room)
    if not sq or Nests.roomSealed(room) or not ok(sq) or not placeAllowed(sq) then return nil end
    counts[key] = (counts[key] or 0) + 1
    return sq:getX(), sq:getY(), sq:getZ(), def, room:getName(), sq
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
                    local d = math.sqrt((e.x - x) ^ 2 + (e.y - y) ^ 2) + (e.level == 3 and Nests.DOOR_PENALTY or 0)
                        + (e.level == 4 and Nests.BARRICADE_PENALTY or 0)
                    if not bestD or d < bestD then best, bestD = e, d end
                end
            end
            breaking = best ~= nil
        end
        if best then
            local barricade = breaking and best.level == 4
            local plan = { kind = "exit", def = def, entrance = best, legs = {
                { x = best.x, y = best.y, z = 0, sound = breaking, barricade = barricade, label = "to the " .. best.kind },
                { x = best.ox, y = best.oy, z = 0, outside = true, sound = breaking, breaking = breaking, barricade = barricade,
                    label = (breaking and "break out through the " or "out through the ") .. best.kind
                        .. (barricade and " (barricaded)" or "") },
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
