-- Watch: periodic snapshots for the log (verbose only).
--   * every zombie Hivelight touched is followed for KEEP_MS: position, how far it moved, AI state, target
--     (only while it is awake: sleeping zombies filled test 11's log with "moved 0.00" lines)
--   * optionally the zombies nearest to the local player ("Watch nearest" in the debug menu)
--   * a summary line: how many zombies are loaded, ours, asleep, walking to a nest

require "Hivelight/Core"
require "Hivelight/State"
local H = Hivelight

local Watch = {
    list = {},          -- zombie -> { untilMs, why, lastX, lastY }
    KEEP_MS = 180000,
    SNAP_MS = 2000,
    SUMMARY_MS = 10000,
    nearest = false,
    NEAREST_COUNT = 3,
}
H.Watch = Watch

function Watch.add(zombie, why)
    local e = Watch.list[zombie]
    if not e then
        e = { lastX = zombie:getX(), lastY = zombie:getY() }
        Watch.list[zombie] = e
    end
    e.untilMs = getTimestampMs() + Watch.KEEP_MS
    e.why = why
end

local function localPlayer()
    if isServer() then return nil end
    return getPlayer()
end

local function addNearest()
    local player = localPlayer()
    local cell = getCell()
    if not player or not cell then return end
    local list = cell:getZombieList()
    local best = {}
    for i = 0, list:size() - 1 do
        local z = list:get(i)
        if not z:isDead() then
            local d = (z:getX() - player:getX()) ^ 2 + (z:getY() - player:getY()) ^ 2
            best[#best + 1] = { z = z, d = d }
        end
    end
    table.sort(best, function(a, b) return a.d < b.d end)
    for i = 1, math.min(Watch.NEAREST_COUNT, #best) do
        if not Watch.list[best[i].z] then Watch.add(best[i].z, "nearest") end
    end
end

local function snapshot()
    local now = getTimestampMs()
    local player = localPlayer()
    for zombie, e in pairs(Watch.list) do
        if now > e.untilMs or zombie:isDead() or not zombie:getCurrentSquare() then
            if not zombie:isUseless() then H.trace("watch", "stop watching " .. H.zid(zombie)
                .. (zombie:isDead() and " (dead)" or (not zombie:getCurrentSquare() and " (unloaded)" or " (time)"))) end
            Watch.list[zombie] = nil
        elseif not zombie:isUseless() then
            local moved = math.sqrt((zombie:getX() - e.lastX) ^ 2 + (zombie:getY() - e.lastY) ^ 2)
            e.lastX, e.lastY = zombie:getX(), zombie:getY()
            local toPlayer = player and string.format(" player %.1f tiles", math.sqrt(
                (zombie:getX() - player:getX()) ^ 2 + (zombie:getY() - player:getY()) ^ 2)) or ""
            local state = zombie:getModData().Hivelight
            H.trace("watch", string.format("[%s] moved %.2f in %ds%s state=%s | ", tostring(e.why), moved,
                Watch.SNAP_MS / 1000, toPlayer, state and tostring(state.state) or "-") .. H.describe(zombie))
        end
    end
end

local STREET_RADIUS = 35

local STREET_LINES = 15     -- [street] lines per summary at most (huge populations)

-- why an awake zombie is on the street
local function streetReason(z, d)
    if z:getTarget() then return "chasing" end
    if d and d.woken then return "woken: " .. tostring(d.woken) end
    if H.Zombies and H.Zombies.homing[z] then return "walking to a nest" end
    if d and d.standUntil then return "standing up to be moved" end
    return d and d.state or "not handled yet"
end

local function summary()
    local cell = getCell()
    if not cell then return end
    local list = cell:getZombieList()
    local total, ours, asleep, homing, owned = list:size(), 0, 0, 0, 0
    local states = {}
    local phase = H.State.get()
    -- the first seconds of a game are not counted: Brain has not visited everyone yet (test 15: 57 street
    -- zombies "not handled yet" at 09:00, all asleep 3 game minutes later)
    local started = H.Brain and H.Brain.startedAt
    local settling = not started or getTimestampMs() - started < (H.Brain.PLACE_GRACE_MS or 20000)
    local daytime = not isServer() and not settling and (phase == "day" or phase == "dawn")
    -- What the player actually sees: awake zombies on the street near a player in daytime should be only
    -- the ones the player disturbed. Each one is logged once with its reason (the author does not always
    -- report what they saw).
    local street, streetSeen, why, lines, extra = 0, 0, {}, 0, 0
    local sitting, others = 0, 0
    -- zombies sharing a tile (test 15: the author saw two standing or sitting on one tile)
    local tiles, stacked, stackedAsleep, stackSamples = {}, 0, 0, {}
    if H.Zombies then
        for _ in pairs(H.Zombies.homing) do homing = homing + 1 end
    end
    for i = 0, total - 1 do
        local z = list:get(i)
        -- NPCs of other mods (Bandits...) are zombies to the game: not counted as sleepers or street zombies
        if H.Brain and not z:isDead() and not H.Brain.isManaged(z) then
            others = others + 1
        else
            local mine = H.Zombies and H.Zombies.isOwnedHere(z)
            if mine then ours = ours + 1 end
            if z:isUseless() then asleep = asleep + 1 end
            if isServer() and z:getOwnerPlayer() then owned = owned + 1 end
            local d = z:getModData().Hivelight
            if d and mine then states[d.state] = (states[d.state] or 0) + 1 end
            -- thumping in daytime: who, where, why (test 13: a zombie inside a building broke an inner door)
            if daytime and d and string.find(tostring(z:getCurrentStateName()), "Thump") then
                if not d.thumpLogged then
                    d.thumpLogged = true
                    local sq = z:getCurrentSquare()
                    local t = z:getThumpTarget()
                    H.info("thump", "THUMPING in daytime: " .. ((sq and sq:getBuilding()) and "INSIDE a building" or "outdoors")
                        .. ", state " .. tostring(d.state) .. (d.woken and (", woken by " .. tostring(d.woken)) or "")
                        .. (H.Zombies and H.Zombies.homing[z] and ", walking (Hivelight)" or "")
                        .. ", thumps " .. (t and tostring(t):gsub("@%x+", "") or "?")
                        .. string.format(", player %.0f tiles", H.nearestPlayerDist(z:getX(), z:getY())) .. " | " .. H.describe(z))
                end
            elseif d then
                d.thumpLogged = nil
            end
            if z:isUseless() and H.Zombies and H.Zombies.isSitting(z) then sitting = sitting + 1 end
            local zsq = z:getCurrentSquare()
            if zsq and not z:isDead() then
                local key = zsq:getX() .. "," .. zsq:getY() .. "," .. zsq:getZ()
                local first = tiles[key]
                if first == nil then
                    tiles[key] = z
                else
                    stacked = stacked + 1
                    if z:isUseless() and (first == true or first:isUseless()) then stackedAsleep = stackedAsleep + 1 end
                    if first ~= true and z:isUseless() and first:isUseless() and #stackSamples < 3 then
                        stackSamples[#stackSamples + 1] = key .. " " .. ((zsq:getBuilding()) and "in" or "out") .. ": "
                            .. H.zid(first) .. " (" .. tostring(first:getModData().Hivelight and first:getModData().Hivelight.state)
                            .. (H.Zombies and H.Zombies.isSitting(first) and ", sitting" or "") .. ") + " .. H.zid(z) .. " ("
                            .. tostring(d and d.state) .. (H.Zombies and H.Zombies.isSitting(z) and ", sitting" or "") .. ")"
                    end
                    tiles[key] = true
                end
            end
            if daytime and not z:isUseless() and not z:isDead() then
                local sq = z:getCurrentSquare()
                if sq and not sq:getBuilding() and H.nearestPlayerDist(z:getX(), z:getY()) <= STREET_RADIUS then
                    street = street + 1
                    local seen = H.seenByLocalPlayer(sq)
                    if seen then streetSeen = streetSeen + 1 end
                    local reason = streetReason(z, d)
                    why[reason] = (why[reason] or 0) + 1
                    if H.Story then H.Story.noteStreet(z, reason) end
                    if d and not d.streetLogged then
                        d.streetLogged = true
                        if lines < STREET_LINES then
                            lines = lines + 1
                            H.info("street", "awake on the street near the player in daytime (" .. reason .. (seen and ", SEEN" or "")
                                .. string.format(", player %.0f tiles", H.nearestPlayerDist(z:getX(), z:getY())) .. ") | " .. H.describe(z))
                        else
                            extra = extra + 1
                        end
                    end
                end
            end
        end
    end
    -- only sleepers are ours: awake crowds (night roamers) share tiles in vanilla too
    if stackedAsleep > 0 then
        H.debug("stack", stackedAsleep .. " ASLEEP zombies share a tile with another sleeper (all sharing, awake too: "
            .. stacked .. "), e.g. " .. table.concat(stackSamples, "; "))
    end
    if extra > 0 then H.info("street", "... and " .. extra .. " more awake on the street (not listed)") end
    if H.Story then H.Story.noteStreetSeen(streetSeen) end
    local stateText = {}
    for k, v in pairs(states) do stateText[#stateText + 1] = k .. " " .. v end
    table.sort(stateText)
    local whyText = {}
    for k, v in pairs(why) do whyText[#whyText + 1] = k .. " " .. v end
    table.sort(whyText)
    local streetText = daytime
        and (" | awake on the street within " .. STREET_RADIUS .. " tiles: " .. street .. " (seen " .. streetSeen .. ")"
            .. (#whyText > 0 and (": " .. table.concat(whyText, ", ")) or "")) or ""
    local player = localPlayer()
    local where = player and string.format(" | player at %.0f,%.0f,%d", player:getX(), player:getY(), math.floor(player:getZ())) or ""
    H.debug("summary", "phase " .. tostring(phase) .. " | zombies loaded " .. total
        .. (isServer() and (", with owner " .. owned) or (", decided here " .. ours))
        .. ", asleep (useless) " .. asleep .. " (sitting " .. sitting .. "), walking " .. homing
        .. (others > 0 and (", not ours (another mod's) " .. others) or "")
        .. " | states: " .. (#stateText > 0 and table.concat(stateText, ", ") or "none")
        .. streetText
        .. (H.Brain and (" | brain" .. (H.Brain.paused and " PAUSED" or "") .. ": " .. H.Brain.takeStats()) or "")
        .. where .. " | game speed " .. tostring(getGameSpeed()) .. (isGamePaused() and " | GAME PAUSED" or ""))
end

local lastSnap, lastSummary = 0, 0
Events.OnTick.Add(function()
    if not H.Log.verbose() then return end
    local now = getTimestampMs()
    if now - lastSnap >= Watch.SNAP_MS then
        lastSnap = now
        if Watch.nearest then addNearest() end
        H.try("watch snapshot", snapshot)
        H.Perf.add("log watch", now)
    end
    if now - lastSummary >= Watch.SUMMARY_MS then
        lastSummary = now
        H.try("watch summary", summary)
        H.Perf.add("log watch", now)
        H.debug("perf", H.Perf.take())
        if H.Nests then H.debug("perf", H.Nests.cacheText()) end
    end
end)

return Watch
