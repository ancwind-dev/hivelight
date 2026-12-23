-- Debug layer on the game's world map (2026-12-23): big hives of the whole map, the player's bases, houses
-- cleared of zombies. Seen by the same people as the debug panel (Debug.canUse), switched off in its zombie
-- tab. It only reads: Hives, Nests and Refill decide everything.
--
-- Drawn after the map's own prerender: over the paper and the stash maps, under the game's buttons and legend.
-- The hives are found by going through every building of the map once, SCAN_MS per frame while it is open.
-- How many zombies are in a building is known only where it is loaded, that is near a player.
-- In MP the bases and cleared houses are not noted (Refill is singleplayer only): the hives alone are shown.

require "Hivelight/Debug"
require "ISUI/Maps/ISWorldMap"
local H = Hivelight
local Config, Debug = H.Config, H.Debug

local Map = {
    SCAN_MS = 4,
    REFRESH_MS = 1000,      -- bases, cleared houses, the text under the mouse
    MIN_PIXELS = 10,        -- a building smaller than this on the screen is drawn as a square this large
    LABEL_SCALE = 0.4,      -- names of hives and bases from this many pixels per tile
}
H.DebugMap = Map

local FONT = UIFont.Small
local COLORS = { hive = { 0.62, 0.12, 0.75 }, base = { 0.1, 0.35, 0.95 }, cleared = { 0.05, 0.55, 0.2 } }

local function T(key, ...) return getText("IGUI_Hivelight_" .. key, ...) end
local function textWidth(s) return getTextManager():MeasureStringX(FONT, s) end
local function lineHeight() return getTextManager():getFontHeight(FONT) end

-- Hives of the whole map ------------------------------------------------------------------------------

local scan = nil        -- { list, n, pos, hives = { def }, kinds = { police = 2 } }

local function scanSlice()
    local list = getWorld():getMetaGrid():getBuildings()
    if not scan or scan.list ~= list then scan = { list = list, n = list:size(), pos = 0, hives = {}, kinds = {} } end
    if scan.pos >= scan.n then return end
    local least = nil
    for _, area in pairs(H.Hives.MIN_AREA) do
        if not least or area < least then least = area end
    end
    local stop = getTimestampMs() + Map.SCAN_MS
    while scan.pos < scan.n do
        local def = list:get(scan.pos)
        scan.pos = scan.pos + 1
        -- the room names are looked at only in a building large enough to be one
        local info = def and def:getArea() >= least and H.Hives.info(def)
        if info then
            scan.hives[#scan.hives + 1] = def
            scan.kinds[info.kind] = (scan.kinds[info.kind] or 0) + 1
        end
        if scan.pos % 50 == 0 and getTimestampMs() >= stop then break end
    end
    if scan.pos >= scan.n then
        local parts = {}
        for kind, n in pairs(scan.kinds) do parts[#parts + 1] = kind .. " " .. n end
        table.sort(parts)
        H.info("map", string.format("looked through %d buildings of the map: %d big hives (%s)", scan.n, #scan.hives,
            table.concat(parts, ", ")))
    end
end

-- What is shown: one entry per building. A base is always blue, a hive stays violet when zombies died in it.

local items, counts, builtAt = {}, { hive = 0, base = 0, cleared = 0 }, 0

local function rebuild()
    local list, byId = {}, {}
    counts = { hive = 0, base = 0, cleared = 0 }
    local function add(def, x, y)
        local id = def and def:getIDString()
        local item = id and byId[id]
        if not item then
            item = def and { def = def, x1 = def:getX(), y1 = def:getY(), x2 = def:getX2(), y2 = def:getY2() }
                or { x1 = x, y1 = y, x2 = x + 1, y2 = y + 1 }
            list[#list + 1] = item
            if id then byId[id] = item end
        end
        return item
    end
    if H.Hives.enabled() and scan then
        for _, def in ipairs(scan.hives) do
            local item = add(def)
            item.hive, item.kind = H.Hives.info(def).kind, "hive"
            counts.hive = counts.hive + 1
        end
    end
    if H.Refill then
        for _, p in ipairs(H.Refill.places()) do
            local item = add(p.def, p.x, p.y)
            item.place = p
            if p.base then item.kind = "base" elseif not item.hive then item.kind = "cleared" end
            local what = p.base and "base" or "cleared"
            counts[what] = counts[what] + 1
        end
    end
    -- hives last, on top of the squares of the houses around them when zoomed out
    items = {}
    for _, kind in ipairs({ "cleared", "base", "hive" }) do
        for _, item in ipairs(list) do
            if item.kind == kind then items[#items + 1] = item end
        end
    end
end

-- The text under the mouse ------------------------------------------------------------------------------

local function describe(item)
    local lines = {}
    local function add(...) lines[#lines + 1] = T(...) end
    if item.hive then lines[1] = T("MapHive", T("Hive_" .. item.hive)) end
    if item.place then add(item.place.base and "MapBase" or "MapCleared") end
    if item.hive then
        local inside, norm, unloaded = H.Nests.hiveCount(item.def)
        local rooms = item.def:getRooms():size()
        if unloaded >= rooms then add("MapUnloaded", tostring(norm))
        else add(unloaded > 0 and "MapInsidePart" or "MapInside", tostring(inside), tostring(norm)) end
        add(H.Hives.draws(item.def) and "MapDraws" or "MapQuiet", tostring(H.Hives.RADIUS))
    elseif item.def then
        local inside, norm = H.Nests.buildingCount(item.def)
        if inside then add("MapInside", tostring(inside), tostring(norm)) else add("MapFar") end
    end
    local p = item.place
    if p and p.base then add("MapNoRefill")
    elseif p then
        add("MapDied", tostring(p.died))
        if not H.Refill.enabled() then add("MapRefillOff")
        elseif p.left > 0 then add("MapRefillIn", string.format("%.0f", math.ceil(p.left)))
        else add("MapRefillDue") end
    end
    lines[#lines + 1] = string.format("%.0f,%.0f", math.floor((item.x1 + item.x2) / 2), math.floor((item.y1 + item.y2) / 2))
    return lines
end

-- Drawing -----------------------------------------------------------------------------------------------

local function box(ui, x, y, w, h)
    ui:drawRect(x, y, w, h, 0.85, 0, 0, 0)
    ui:drawRectBorder(x, y, w, h, 1, 0.4, 0.4, 0.4)
end

local function corners(api, item)
    return api:worldToUIX(item.x1, item.y1), api:worldToUIY(item.x1, item.y1),
        api:worldToUIX(item.x2, item.y1), api:worldToUIY(item.x2, item.y1),
        api:worldToUIX(item.x2, item.y2), api:worldToUIY(item.x2, item.y2),
        api:worldToUIX(item.x1, item.y2), api:worldToUIY(item.x1, item.y2)
end

-- Returns the middle of the building on the screen, or nil when it is outside the map window.
local function drawBuilding(ui, item)
    local api, c, half = ui.mapAPI, COLORS[item.kind], Map.MIN_PIXELS / 2
    local ax, ay, bx, by, cx, cy, dx, dy = corners(api, item)
    local mx, my = (ax + cx) / 2, (ay + cy) / 2
    -- both diagonals: in the slanted view one of them is short
    local reach = (math.abs(ax - cx) + math.abs(ay - cy) + math.abs(bx - dx) + math.abs(by - dy)) / 2
    if mx < -reach or my < -reach or mx > ui.width + reach or my > ui.height + reach then return nil end
    item.small = reach < Map.MIN_PIXELS * 1.5
    if item.small then
        ui:drawRect(mx - half, my - half, half * 2, half * 2, 0.9, c[1], c[2], c[3])
        ui:drawRectBorder(mx - half, my - half, half * 2, half * 2, 1, 1, 1, 1)
    else
        ui:drawPolygon(nil, ax, ay, bx, by, cx, cy, dx, dy, c[1], c[2], c[3], 0.4)
        local java = ui.javaObject
        java:DrawLine(nil, ax, ay, bx, by, 2, c[1], c[2], c[3], 1)
        java:DrawLine(nil, bx, by, cx, cy, 2, c[1], c[2], c[3], 1)
        java:DrawLine(nil, cx, cy, dx, dy, 2, c[1], c[2], c[3], 1)
        java:DrawLine(nil, dx, dy, ax, ay, 2, c[1], c[2], c[3], 1)
    end
    return mx, my
end

-- The building the mouse is in (the smallest one); zoomed out, else the nearest square under it.
local function underMouse(ui, mx, my)
    local wx, wy, half = ui.mapAPI:uiToWorldX(mx, my), ui.mapAPI:uiToWorldY(mx, my), Map.MIN_PIXELS / 2
    local inside, insideArea, near, nearD = nil, nil, nil, nil
    for _, item in ipairs(items) do
        if item.sx then
            if wx >= item.x1 and wx < item.x2 and wy >= item.y1 and wy < item.y2 then
                local area = (item.x2 - item.x1) * (item.y2 - item.y1)
                if not inside or area < insideArea then inside, insideArea = item, area end
            elseif item.small then
                local dx, dy = math.abs(mx - item.sx), math.abs(my - item.sy)
                if dx <= half and dy <= half and (not near or dx + dy < nearD) then near, nearD = item, dx + dy end
            end
        end
    end
    return inside or near
end

local function drawLabel(ui, item)
    local text = item.kind == "base" and T("MapBase") or T("Hive_" .. item.hive)
    local w, h = textWidth(text) + 8, lineHeight() + 2
    ui:drawRect(item.sx - w / 2, item.sy - h / 2, w, h, 0.7, 0, 0, 0)
    ui:drawText(text, item.sx - w / 2 + 4, item.sy - h / 2 + 1, 1, 1, 1, 1, FONT)
end

local tip = { at = 0 }      -- { item key, lines, at }

local function drawTip(ui, item, mx, my)
    local now = getTimestampMs()
    local key = item.x1 .. "," .. item.y1
    if tip.key ~= key or now - tip.at >= Map.REFRESH_MS then
        local new = tip.key ~= key
        tip = { key = key, lines = describe(item), at = now }
        if new then
            H.debug("map", string.format("under the mouse: %s %s%s", item.kind, key, item.hive and ("; " .. item.hive .. ", "
                .. (H.Hives.draws(item.def) and "draws" or "draws nobody")) or ""))
        end
    end
    local w, lh = 0, lineHeight()
    for _, line in ipairs(tip.lines) do w = math.max(w, textWidth(line)) end
    w = w + 16
    local h = #tip.lines * lh + 12
    local x, y = mx + 18, my + 18
    if x + w > ui.width then x = math.max(0, mx - w - 8) end
    if y + h > ui.height then y = math.max(0, my - h - 8) end
    box(ui, x, y, w, h)
    for i, line in ipairs(tip.lines) do
        local g = i == 1 and 1 or 0.85
        ui:drawText(line, x + 8, y + 6 + (i - 1) * lh, g, g, g, 1, FONT)
    end
end

local function drawLegend(ui)
    local hives
    if not H.Hives.enabled() then hives = T("OptionOff")
    elseif scan and scan.pos < scan.n then hives = T("MapSearching", string.format("%.0f", math.floor(100 * scan.pos / scan.n)))
    else hives = tostring(counts.hive) end
    local rows = { { "hive", T("MapHives", hives) } }
    if not isClient() then
        rows[2] = { "base", T("MapBases", tostring(counts.base)) }
        rows[3] = { "cleared", T("MapCleareds", tostring(counts.cleared)) }
    end
    local title, note = T("MapTitle"), T("MapNote")
    local lh = lineHeight()
    local w = math.max(textWidth(title), textWidth(note))
    for _, r in ipairs(rows) do w = math.max(w, textWidth(r[2]) + lh + 6) end
    w = w + 20
    local h = (#rows + 2) * (lh + 4) + 12
    local x, y = 10, ui.height - h - 10
    box(ui, x, y, w, h)
    ui:drawText(title, x + 10, y + 8, 1, 1, 1, 1, FONT)
    for i, r in ipairs(rows) do
        local ry, c = y + 8 + i * (lh + 4), COLORS[r[1]]
        ui:drawRect(x + 10, ry + 2, lh - 4, lh - 4, 1, c[1], c[2], c[3])
        ui:drawText(r[2], x + 10 + lh + 6, ry, 1, 1, 1, 1, FONT)
    end
    ui:drawText(note, x + 10, y + 8 + (#rows + 1) * (lh + 4), 0.65, 0.65, 0.65, 1, FONT)
end

local lastDraw, broken = 0, false

function Map.draw(ui)
    if broken or not Debug.map or not getPlayer() or not Debug.canUse() then return end
    local now = getTimestampMs()
    local opened = now - lastDraw > 1000
    lastDraw = now
    if H.Hives.enabled() then scanSlice() end
    if opened or now - builtAt >= Map.REFRESH_MS then
        builtAt = now
        rebuild()
    end
    if opened then
        H.info("map", string.format("map open: hives %s, bases %d, cleared houses %d", H.Hives.enabled() and tostring(counts.hive)
            or "off", counts.base, counts.cleared))
    end
    for _, item in ipairs(items) do item.sx, item.sy = drawBuilding(ui, item) end
    if ui.mapAPI:getWorldScale() >= Map.LABEL_SCALE then
        for _, item in ipairs(items) do
            if item.sx and (item.kind == "base" or item.hive) then drawLabel(ui, item) end
        end
    end
    drawLegend(ui)
    local mx, my = ui:getMouseX(), ui:getMouseY()
    local item = ui:isPointOver(getMouseX(), getMouseY()) and underMouse(ui, mx, my)
    if item then drawTip(ui, item, mx, my) else tip.key = nil end
end

-- An error here would come back every frame: the layer is left off until the switch is flipped.
function Map.reset() broken = false end

local prerender = ISWorldMap.prerender
function ISWorldMap:prerender()
    prerender(self)
    if not broken and not H.try("debug map", Map.draw, self) then broken = true end
end

return Map
