-- Big hives (sandbox BigHives, 2026-12-22, off by default): hospitals, prisons, police stations and malls
-- hold more sleepers and by day draw them from afar.
--   more:   a room of a hive takes one zombie per TILES_PER_ZOMBIE tiles (other rooms: Nests.TILES_PER_ZOMBIE);
--           the overfill limit is lowered to match, so at its fullest a hive is as crowded as any full house
--   afar:   a zombie nobody sees, put into a nest within RADIUS tiles of a hive, goes to the hive with
--           SHARE percent (Nests.roomSpot), up to the hive's norm or MAX_DRAWN, never into its overfill
--   on foot: zombies in sight at dawn walk up to WALK_BONUS tiles further to reach one (Nests.planFor)
-- Nobody is drawn into the player's base, nor into a hive with zombies killed in it less than
-- Refill.AFTER_HOURS after a player was last there (Refill.quiet): clearing a hospital must be worth it.
-- Zombies may still pick such a building as an ordinary nest, as with the option off.
--
-- What a building is comes from its room names, the same on every machine. The names are from the game's
-- code and our logs, the sizes were chosen by judgment: every hive found is logged once, and so is every
-- large building that is not one, to correct this list from real maps.

require "Hivelight/Core"
require "Hivelight/Config"
local H = Hivelight
local Config = H.Config

local Hives = {
    RADIUS = 120,
    SHARE = 50,
    TILES_PER_ZOMBIE = 4,
    OVERFILL = 2,
    MAX_DRAWN = 400,            -- a hive with this many in its loaded rooms draws nobody more (the big prison's norm is 7400)
    COUNT_MS = 1000,            -- they are counted again this often
    WALK_BONUS = 15,
    FULL_MS = 3000,             -- a hive with no room found is not asked again this long
    MIN_AREA = { prison = 300, hospital = 300, police = 200, mall = 1500 },   -- floor tiles, all floors
    BIG_SHOP_AREA = 800,        -- one big store alone (gigamart, department store)
    MALL_SHOPS = 4,             -- or this many different kinds of shop under one roof
    LOG_AREA = 1500,            -- a building this large that is no hive is logged
    AREA = 16,                  -- hives near are cached per block of the map, like Nests.AREA
    CACHE_MAX = 400,
    stats = { placed = 0, full = 0, quiet = 0, enough = 0 },
}
H.Hives = Hives

-- A police station has prisoncells too (Rosewood, test 2026-12-22), and a prison has a policeoffice: rooms only
-- one of them has decide, cells alone count as a prison.
local PRISON = { prisonlaundry = true, prisonlocker = true, prisonstorage = true, prisonerbelongings = true }
local CELLS = { prisoncells = true }
local HOSPITAL = { hospitalroom = true }
-- A house with a gun room has a policegunstorage as well (7768,11913): alone it counts only where nobody lives.
local POLICE = { policestorage = true, policelocker = true, policearchive = true,
    policegarage = true, policeoutfitstorage = true, policeswat = true, cells = true }
-- Buildings that look like a hive by single rooms and are none (the whole map looked through, 2026-12-23):
-- the airport has cells and shops, a warehouse has rooms named after the shops its goods are for.
local NEVER = { baggageroom = true, baggagesearch = true, factorystorage = true }
local BIG_SHOP = { gigamart = true, departmentstore = true }
-- Shops by name: RoomDef:isShop() is false for every room (the game's room tables never set it). Any "...store"
-- is a shop, and these.
local SHOP = { gigamart = true, grocery = true, pharmacy = true, carsupply = true, movierental = true, pawnshop = true,
    kitchenwares = true, camping = true, hunting = true, outdoorsupply = true, armysurplus = true, walletshop = true,
    plazastore1 = true, weddingstoredress = true, weddingstoresuit = true }
local function isShop(name) return SHOP[name] == true or string.sub(name, -5) == "store" end

function Hives.enabled() return Config.get("BigHives") == true end

-- Building id -> { kind, area } or false (not a hive)
local known = {}

local function classify(def)
    local rooms = def:getRooms()
    local n = rooms and rooms:size() or 0
    local area, shopKinds, bigShop, has = 0, 0, false, {}
    local names, nameCount = {}, 0
    for i = 0, n - 1 do
        local room = rooms:get(i)
        local name = tostring(room:getName())
        area = area + (room:getArea() or 0)
        if not names[name] then
            names[name], nameCount = true, nameCount + 1
            if PRISON[name] then has.prison = true end
            if CELLS[name] then has.cells = true end
            if HOSPITAL[name] then has.hospital = true end
            if POLICE[name] then has.police = true end
            if NEVER[name] then has.never = true end
            if BIG_SHOP[name] then bigShop = true end
            if isShop(name) then shopKinds = shopKinds + 1 end
        end
    end
    if names.policegunstorage and not names.livingroom then has.police = true end
    local kind
    for _, k in ipairs({ "prison", "hospital", "police" }) do
        if not kind and has[k] and area >= Hives.MIN_AREA[k] then kind = k end
    end
    if not kind and has.cells and not has.police and area >= Hives.MIN_AREA.prison then kind = "prison" end
    if not kind and ((bigShop and area >= Hives.BIG_SHOP_AREA)
        or (shopKinds >= Hives.MALL_SHOPS and area >= Hives.MIN_AREA.mall)) then kind = "mall" end
    if has.never then kind = nil end
    if H.Log.verbose() and (kind or area >= Hives.LOG_AREA) then
        local list = {}
        for name in pairs(names) do list[#list + 1] = name end
        table.sort(list)
        local more = #list > 30
        while #list > 30 do list[#list] = nil end
        H.debug("hive", string.format("building %s (%d,%d - %d,%d) is %s: %d tiles in %d rooms, %d kinds of shop, rooms: %s",
            def:getIDString(), def:getX(), def:getY(), def:getX2(), def:getY2(),
            kind and ("a big hive, " .. kind) or "large but NOT a hive", area, n, shopKinds,
            table.concat(list, " ") .. (more and " ..." or "")))
    end
    return kind and { kind = kind, area = area } or false
end

-- { kind = "hospital" | "prison" | "police" | "mall", area } or nil. Does not ask the sandbox option.
function Hives.info(def)
    local key = def:getIDString()
    local h = known[key]
    if h == nil then
        h = classify(def)
        known[key] = h
    end
    return h or nil
end

-- Is this building a big hive now (option on)?
function Hives.is(def) return def ~= nil and Hives.enabled() and Hives.info(def) ~= nil end

local function distance(def, x, y)
    local dx = (x < def:getX() and def:getX() - x) or (x > def:getX2() and x - def:getX2()) or 0
    local dy = (y < def:getY() and def:getY() - y) or (y > def:getY2() and y - def:getY2()) or 0
    return math.sqrt(dx * dx + dy * dy)
end
Hives.distance = distance

local found = ArrayList.new()
local blocks, blockCount = {}, 0

-- Hives within RADIUS of (x, y), nearest first: { { def, d, kind } }.
function Hives.near(x, y)
    local bx, by = math.floor(x / Hives.AREA), math.floor(y / Hives.AREA)
    local key = bx .. ":" .. by
    local defs = blocks[key]
    if not defs then
        defs = {}
        found:clear()
        local size = Hives.AREA + 2 * Hives.RADIUS
        getWorld():getMetaGrid():getBuildingsIntersecting(bx * Hives.AREA - Hives.RADIUS, by * Hives.AREA - Hives.RADIUS,
            size, size, found)
        for i = 0, found:size() - 1 do
            local def = found:get(i)
            if Hives.info(def) then defs[#defs + 1] = def end
        end
        if blockCount >= Hives.CACHE_MAX then blocks, blockCount = {}, 0 end
        blocks[key], blockCount = defs, blockCount + 1
    end
    local list = {}
    for _, def in ipairs(defs) do
        local d = distance(def, x, y)
        if d <= Hives.RADIUS then list[#list + 1] = { def = def, d = d, kind = Hives.info(def).kind } end
    end
    if #list > 1 then table.sort(list, function(a, b) return a.d < b.d end) end
    return list
end

-- May zombies be drawn into this hive now? Not the player's base, not a hive cleared lately.
function Hives.draws(def)
    if H.Nests.isPlayerHome(def) then return false end
    if H.Refill and H.Refill.quiet(def) then return false end
    return true
end

-- The hives around a point, for the log and the debug menu.
function Hives.text(x, y)
    if not Hives.enabled() then return "big hives: option off" end
    local parts = {}
    for i, h in ipairs(Hives.near(x, y)) do
        if i > 4 then break end
        local inside, norm, unloaded = H.Nests.hiveCount(h.def)
        parts[#parts + 1] = string.format("%s %s %.0f tiles away: %d asleep or awake in it, norm %d%s%s", h.kind, h.def:getIDString(),
            h.d, inside, norm, unloaded > 0 and string.format(", %d rooms not loaded", unloaded) or "",
            Hives.draws(h.def) and "" or ", draws nobody (the player's base, or cleared lately)")
    end
    return string.format("big hives within %d tiles: %s | drawn in so far %d, found full %d, passed over as cleared or a base %d, as holding %d already %d",
        Hives.RADIUS, #parts > 0 and table.concat(parts, "; ") or "none", Hives.stats.placed, Hives.stats.full, Hives.stats.quiet,
        Hives.MAX_DRAWN, Hives.stats.enough)
end

return Hives
