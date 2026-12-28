-- Snapshot: everything a zombie carries from birth, written to a plain table (Hibernate keeps it in global
-- ModData) and put back on a new zombie, so the zombie that comes back from the reserve is the same one.
--
-- Kept:
--   name (descriptor), no teeth, crawler;
--   skin texture (with the rot stage in its name), skin colour, hair, beard, their colours, body hair;
--   blood, dirt and holes per body part; body visuals (wounds);
--   every clothing item: type, colour, hue, texture, decal, blood, dirt, holes and patches per body part;
--   items attached to the body (a knife in the back) with condition and blood;
--   the items it drops at death (car and house keys with their key id, story items), via DoZombieInventory.
-- Not kept: the random loot in pockets and bags. The game rolls it when the corpse is first searched
-- (ItemPickerJava: "inventorymale" / "inventoryfemale", "Zombie Bag"); a living zombie has none.
--
-- Levels (blood, dirt) are kept in 36 steps, one character per body part: a difference of 1/70 at most,
-- not visible. Colours are kept as 8-bit RGB.

require "Hivelight/Core"
local H = Hivelight

local Snapshot = {
    LEVELS = 35,
    stats = { taken = 0, takeMs = 0, takeMax = 0, applied = 0, applyMs = 0, applyMax = 0, failed = 0 },
}
H.Snapshot = Snapshot

local DIGITS = "0123456789abcdefghijklmnopqrstuvwxyz"

local parts = nil   -- BloodBodyPartType by position 1..n (index 0..n-1)
local function partList()
    if not parts then
        parts = {}
        local n = BloodBodyPartType.MAX:index()
        for i = 0, n - 1 do parts[i + 1] = BloodBodyPartType.FromIndex(i) end
    end
    return parts
end

local digits = {}
for i = 0, #DIGITS - 1 do digits[i] = string.sub(DIGITS, i + 1, i + 1) end
local function undigit(c) local i = string.find(DIGITS, c, 1, true) return i and i - 1 or 0 end

-- "<part><level>" for every part with a level above 0, e.g. "8k9c" = Head 20/35, Neck 12/35.
-- Runs over every part of every item of clothing (~500 calls into the game a zombie): kept short.
local floor = math.floor
local function levels(obj, getter)
    local list, get, top, text = partList(), obj[getter], Snapshot.LEVELS, nil
    for i = 1, #list do
        local v = get(obj, list[i]) or 0
        if v > 0.001 then
            local l = floor((v < 1 and v or 1) * top + 0.5)
            text = (text or "") .. digits[i - 1] .. digits[l < 1 and 1 or l]
        end
    end
    return text
end
-- blood: most clothes have none, the game says so in one call
local function bloodLevels(obj)
    if (obj:getTotalBlood() or 0) <= 0 then return nil end
    return levels(obj, "getBlood")
end

local function setLevels(obj, setter, text)
    if not text then return end
    local list = partList()
    for k = 1, #text - 1, 2 do
        local p = list[undigit(string.sub(text, k, k)) + 1]
        if p then obj[setter](obj, p, undigit(string.sub(text, k + 1, k + 1)) / Snapshot.LEVELS) end
    end
end

-- "<part>" for every part where the flag is set (holes, patches).
local function flags(obj, getter)
    local list, get, text = partList(), obj[getter], nil
    for i = 1, #list do
        if (get(obj, list[i]) or 0) > 0 then text = (text or "") .. digits[i - 1] end
    end
    return text
end

local function setFlags(obj, setter, text)
    if not text then return end
    local list = partList()
    for k = 1, #text do
        local p = list[undigit(string.sub(text, k, k)) + 1]
        if p then obj[setter](obj, p) end
    end
end

local function colour(c)
    if not c then return nil end
    return string.format("%02x%02x%02x", c:getRedInt(), c:getGreenInt(), c:getBlueInt())
end

-- The middle of the 8-bit step: never a whole number (ImmutableColor has (int, int, int) and (float,
-- float, float) constructors, a Lua 1 or 0 could pick the int one, 1/255), and the game's getRedInt()
-- (float * 255, cut down) gives the same 8 bits back (test 55: 0.9995 came back as fe, not ff).
local function channel(hex)
    return ((tonumber(hex, 16) or 0) + 0.5) / 255
end

local function makeColour(text)
    if not text or #text ~= 6 then return nil end
    return ImmutableColor.new(channel(string.sub(text, 1, 2)), channel(string.sub(text, 3, 4)),
        channel(string.sub(text, 5, 6)))
end

local function finite(v) return v and v == v and v < 1e30 and v > -1e30 end

local function nonEmpty(s) if s ~= nil and s ~= "" then return s end return nil end

---------------------------------------------------------------------------------------------------
-- items

local function itemRecord(item)
    local r = { t = item:getFullType() }
    local okKey, key = pcall(function() return item:getKeyId() end)
    if okKey and key and key ~= -1 then r.k = key end
    r.n = item:getName()
    if item:isCustomName() then r.cn = true end
    local okCond, cond = pcall(function() return item:getCondition() end)
    if okCond and cond then r.c = cond end
    local okBlood, blood = pcall(function() return item:getBloodLevel() end)
    if okBlood and blood and blood > 0 then r.b = blood end
    if instanceof(item, "InventoryContainer") then
        local inner = item:getItemContainer() and item:getItemContainer():getItems()
        if inner and inner:size() > 0 then
            r.ch = {}
            for i = 0, inner:size() - 1 do r.ch[#r.ch + 1] = itemRecord(inner:get(i)) end
        end
    end
    return r
end

local function makeItem(r)
    local okMake, item = pcall(instanceItem, r.t)
    if not okMake or not item then return nil end
    if r.k then pcall(function() item:setKeyId(r.k) end) end
    if r.n and item:getName() ~= r.n then item:setName(r.n) end
    if r.cn then item:setCustomName(true) end
    if r.c then pcall(function() item:setCondition(r.c) end) end
    if r.b then pcall(function() item:setBloodLevel(r.b) end) end
    if r.ch and instanceof(item, "InventoryContainer") and item:getItemContainer() then
        local inv = item:getItemContainer()
        for _, child in ipairs(r.ch) do
            local c = makeItem(child)
            if c then inv:AddItem(c) end
        end
    end
    return item
end
Snapshot.makeItem = makeItem

---------------------------------------------------------------------------------------------------
-- clothing

local function clothingRecord(iv)
    local r = { t = iv:getItemType(), c = nonEmpty(iv:getClothingItemName()), a = nonEmpty(iv:getAlternateModelName()) }
    local hue = iv:getHue()
    if finite(hue) then r.h = hue end
    r.tn = colour(iv:getTint())
    r.bt = iv:getBaseTexture()
    r.tc = iv:getTextureChoice()
    local ci = iv:getClothingItem()
    if ci then r.d = nonEmpty(iv:getDecal(ci)) end
    r.B = bloodLevels(iv)
    r.D = levels(iv, "getDirt")
    if iv:getHolesNumber() > 0 then r.O = flags(iv, "getHole") end
    if iv:getBasicPatchesNumber() > 0 then r.P = flags(iv, "getBasicPatch") end
    r.PD = flags(iv, "getDenimPatch")
    r.PL = flags(iv, "getLeatherPatch")
    return r
end

local function makeClothing(r)
    local iv = ItemVisual.new()
    iv:setItemType(r.t)
    if r.c then iv:setClothingItemName(r.c) end
    if r.a then iv:setAlternateModelName(r.a) end
    if r.h then iv:setHue(r.h) end
    local tint = makeColour(r.tn)
    if tint then iv:setTint(tint) end
    if r.bt then iv:setBaseTexture(r.bt) end
    if r.tc then iv:setTextureChoice(r.tc) end
    if r.d then iv:setDecal(r.d) end
    setLevels(iv, "setBlood", r.B)
    setLevels(iv, "setDirt", r.D)
    setFlags(iv, "setHole", r.O)
    setFlags(iv, "setBasicPatch", r.P)
    setFlags(iv, "setDenimPatch", r.PD)
    setFlags(iv, "setLeatherPatch", r.PL)
    return iv
end

---------------------------------------------------------------------------------------------------
-- body

local function bodyRecord(hv)
    local r = {
        s = nonEmpty(hv:getSkinTexture()), si = hv:getSkinTextureIndex(), sc = colour(hv:getSkinColor()),
        hm = nonEmpty(hv:getHairModel()), hc = colour(hv:getHairColor()),
        bm = nonEmpty(hv:getBeardModel()), bc = colour(hv:getBeardColor()),
        nh = colour(hv:getNaturalHairColor()), nb = colour(hv:getNaturalBeardColor()),
        bh = hv:getBodyHairIndex(), na = nonEmpty(hv:getNonAttachedHair()),
        B = bloodLevels(hv), D = levels(hv, "getDirt"), O = flags(hv, "getHole"),
    }
    local bv = hv:getBodyVisuals()
    if bv and bv:size() > 0 then
        r.bv = {}
        for i = 0, bv:size() - 1 do r.bv[#r.bv + 1] = bv:get(i):getItemType() end
    end
    return r
end

local function applyBody(hv, r)
    hv:clear()      -- skin, hair, beard, blood, dirt, holes, body visuals (not the outfit)
    if r.si then hv:setSkinTextureIndex(r.si) end
    if r.s then hv:setSkinTextureName(r.s) end
    local c = makeColour(r.sc) if c then hv:setSkinColor(c) end
    if r.hm then hv:setHairModel(r.hm) end
    c = makeColour(r.hc) if c then hv:setHairColor(c) end
    if r.bm then hv:setBeardModel(r.bm) end
    c = makeColour(r.bc) if c then hv:setBeardColor(c) end
    c = makeColour(r.nh) if c then hv:setNaturalHairColor(c) end
    c = makeColour(r.nb) if c then hv:setNaturalBeardColor(c) end
    if r.bh then hv:setBodyHairIndex(r.bh) end
    if r.na then hv:setNonAttachedHair(r.na) end
    setLevels(hv, "setBlood", r.B)
    setLevels(hv, "setDirt", r.D)
    setFlags(hv, "setHole", r.O)
    for _, t in ipairs(r.bv or {}) do hv:addBodyVisualFromItemType(t) end
end

---------------------------------------------------------------------------------------------------

-- Everything the zombie has. withDeathItems: also the items it drops at death. That goes through
-- DoZombieInventory (the list is private), which builds its corpse inventory and empties the list:
-- only for a zombie that is about to leave the world (or one the self-test gives the items back to).
function Snapshot.take(zombie, withDeathItems)
    local start = getTimestampMs()
    local s = {}
    local desc = zombie:getDescriptor()
    if desc then s.fn, s.sn = nonEmpty(desc:getForename()), nonEmpty(desc:getSurname()) end
    if zombie:isNoTeeth() then s.nt = true end
    s.body = bodyRecord(zombie:getHumanVisual())
    s.wear = {}
    local visuals = zombie:getItemVisuals()
    for i = 0, visuals:size() - 1 do s.wear[#s.wear + 1] = clothingRecord(visuals:get(i)) end
    local attached = zombie:getAttachedItems()
    if attached and attached:size() > 0 then
        s.att = {}
        for i = 0, attached:size() - 1 do
            local a = attached:get(i)
            if a and a:getItem() then
                local r = itemRecord(a:getItem())
                r.at = a:getLocation()
                s.att[#s.att + 1] = r
            end
        end
    end
    if withDeathItems then
        zombie:DoZombieInventory()
        local items = zombie:getInventory():getItems()
        local worn = zombie:getWornItems()
        for i = 0, items:size() - 1 do
            local item = items:get(i)
            if not (worn and worn:contains(item)) and not zombie:isAttachedItem(item) then
                s.drop = s.drop or {}
                s.drop[#s.drop + 1] = itemRecord(item)
            end
        end
    end
    local ms = getTimestampMs() - start
    local st = Snapshot.stats
    st.taken, st.takeMs = st.taken + 1, st.takeMs + ms
    if ms > st.takeMax then st.takeMax = ms end
    return s
end

-- The items it drops at death (Snapshot.take with withDeathItems).
function Snapshot.giveDeathItems(zombie, list)
    for _, r in ipairs(list or {}) do
        local item = makeItem(r)
        if item then zombie:addItemToSpawnAtDeath(item) end
    end
end

-- Puts a snapshot on a zombie (a new one from addZombiesInOutfit). true if it all went on.
function Snapshot.apply(zombie, s)
    local start = getTimestampMs()
    local ok, err = pcall(function()
        local desc = zombie:getDescriptor()
        if desc then
            if s.fn then desc:setForename(s.fn) end
            if s.sn then desc:setSurname(s.sn) end
        end
        zombie:setNoTeeth(s.nt == true)
        applyBody(zombie:getHumanVisual(), s.body or {})
        local visuals = zombie:getItemVisuals()
        visuals:clear()
        for _, r in ipairs(s.wear or {}) do visuals:add(makeClothing(r)) end
        zombie:clearAttachedItems()
        for _, r in ipairs(s.att or {}) do
            local item = makeItem(r)
            if item and r.at then zombie:setAttachedItem(r.at, item) end
        end
        zombie:clearItemsToSpawnAtDeath()
        Snapshot.giveDeathItems(zombie, s.drop)
        zombie:resetModelNextFrame()
    end)
    local ms = getTimestampMs() - start
    local st = Snapshot.stats
    st.applied, st.applyMs = st.applied + 1, st.applyMs + ms
    if ms > st.applyMax then st.applyMax = ms end
    if not ok then
        st.failed = st.failed + 1
        H.warn("snapshot", "could not put the saved look back on " .. H.zid(zombie) .. ": " .. tostring(err))
    end
    return ok
end

---------------------------------------------------------------------------------------------------
-- comparison (self-test)

local function same(a, b)
    if type(a) == "number" and type(b) == "number" then return math.abs(a - b) < 0.01 end
    return a == b
end

local function diffTable(path, a, b, out)
    a, b = a or {}, b or {}
    local keys = {}
    for k in pairs(a) do keys[k] = true end
    for k in pairs(b) do keys[k] = true end
    for k in pairs(keys) do
        local va, vb = a[k], b[k]
        local p = path .. "." .. tostring(k)
        if type(va) == "table" or type(vb) == "table" then
            diffTable(p, type(va) == "table" and va or {}, type(vb) == "table" and vb or {}, out)
        elseif not same(va, vb) then
            out[#out + 1] = string.format("%s: %s -> %s", p, tostring(va), tostring(vb))
        end
    end
    return out
end

-- Differences between two snapshots, as "path: before -> after" lines (empty = the same zombie).
function Snapshot.diff(a, b)
    local out = diffTable("", a, b, {})
    table.sort(out)
    return out
end

-- Short description for the log.
function Snapshot.text(s)
    local function n(t) return t and #t or 0 end
    return string.format("%s %s, %d clothing, %d attached, %d dropped at death%s", tostring(s.fn), tostring(s.sn),
        n(s.wear), n(s.att), n(s.drop), s.body and s.body.B and (", blood " .. s.body.B) or "")
end

function Snapshot.statsText()
    local st = Snapshot.stats
    return string.format("snapshots: taken %d (%.2f ms each, most %d ms), put back %d (%.2f ms each, most %d ms), failed %d",
        st.taken, st.taken > 0 and st.takeMs / st.taken or 0, st.takeMax,
        st.applied, st.applied > 0 and st.applyMs / st.applied or 0, st.applyMax, st.failed)
end

return Snapshot
