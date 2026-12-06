-- Compatibility: Spawn Selector (Workshop 3772052709, mod id SpawnSelector, checked against 1.1.0).
-- After creating a character the player waits on a remote "staging" tile with the game paused, picks a
-- spot on the map and is moved there. What it does that matters to us:
--   * the pause on its map outlasts our game-start grace: the player arrived to a street full of awake
--     zombies in sight that Hivelight would not move (only walk, in front of the player);
--   * for ARRIVAL_GRACE_MS after the arrival it deletes every zombie within ARRIVAL_SAFE_RADIUS of the
--     spot and in its room, and around the staging tile while someone is choosing: zombies we move
--     there would just be deleted.
-- So: the arrival counts as a fresh start for that player (API.playerArrived), and instant moves skip
-- the squares it is about to clear (API.addPlaceFilter). Hivelight also notices the jump by itself
-- (Brain.checkArrivals); this module makes it longer (the new area streams in for a while) and exact.

require "Hivelight/Compat"
local H = Hivelight

local ARRIVAL_MS = 30000        -- our arrival window: the destination's chunks load in during the first seconds
local MARGIN = 3                -- tiles beyond its clearing radius we keep free too

-- its constants, read live when the mod exposes them (the global table exists only with the mod active)
local function ss() return SpawnSelector end
local function const(name, default)
    local t = ss()
    local v = t and t[name]
    return type(v) == "number" and v or default
end
local function staging()
    local t = ss()
    if t and t.getStaging then
        local ok, st = pcall(t.getStaging)
        if ok and st and st.x then return st end
    end
    return { x = 10609, y = 15113, z = 0 }
end

local arrivals = {}             -- { x, y, z, untilMs, room } per arrival still being cleared
local done = {}                 -- player number -> SpawnSelectorComplete seen last time

local function refuse(sq)
    local x, y, z = sq:getX() + 0.5, sq:getY() + 0.5, sq:getZ()
    local now = getTimestampMs()
    for i = #arrivals, 1, -1 do
        local a = arrivals[i]
        if now >= a.untilMs then
            table.remove(arrivals, i)
        else
            local r = const("ARRIVAL_SAFE_RADIUS", 20) + MARGIN
            if z == a.z and ((x - a.x) ^ 2 + (y - a.y) ^ 2 <= r * r or (a.room and sq:getRoom() == a.room)) then
                return true
            end
        end
    end
    local st = staging()
    local r = const("SELECTION_SAFE_RADIUS", 30) + MARGIN
    return z == (st.z or 0) and (x - st.x - 0.5) ^ 2 + (y - st.y - 0.5) ^ 2 <= r * r
end

local function check(API)
    local list = IsoPlayer.getPlayers()
    if not list then return end
    for i = 0, list:size() - 1 do
        local p = list:get(i)
        if p and not p:isDead() then
            local key = p:getPlayerNum()
            local complete = p:getModData().SpawnSelectorComplete == true
            if done[key] == false and complete then
                local sq = p:getCurrentSquare()
                arrivals[#arrivals + 1] = {
                    x = p:getX(), y = p:getY(), z = math.floor(p:getZ()),
                    room = sq and sq:getRoom() or nil,
                    untilMs = getTimestampMs() + const("ARRIVAL_GRACE_MS", 15000) + 5000,
                }
                H.info("compat", string.format("Spawn Selector: %s spawned at %.0f,%.0f,%d", tostring(p:getUsername()),
                    p:getX(), p:getY(), math.floor(p:getZ())))
                API.playerArrived("SpawnSelector", p, ARRIVAL_MS)
            end
            done[key] = complete
        end
    end
end

H.Compat.define({
    id = "SpawnSelector",
    mods = { "SpawnSelector" },
    init = function(API)
        API.addPlaceFilter("SpawnSelector", function(sq) return not refuse(sq) end)
        local last = 0
        Events.OnTick.Add(function()
            local now = getTimestampMs()
            if now - last < 250 then return end
            last = now
            H.try("compat SpawnSelector", check, API)
        end)
    end,
})
