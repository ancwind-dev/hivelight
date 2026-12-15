-- Stage 2: sleeping zombies wake up.
--   noise      a sound (OnWorldSound) within part of its radius; walls and floors muffle it
--   attacked   a sleeping zombie was hit: it wakes, and so do its nest-mates
--   player     a player right next to a sleeper in the same building (or both outdoors)
--   light      a lit flashlight (or lantern) shining at a sleeper: within part of its light distance, in
--              the cone it points (a lantern lights all around, but not as far), seen by the player or
--              in the same building
--   nest-mate  woken by a zombie next to it that was attacked or found by a player
-- A woken zombie stays awake Zombies.WOKEN_MS and as long as it chases someone; then Brain sends it
-- back to a nest. Ignored: zombies (their own thumping), TVs and radios (they play all day in houses),
-- invisible / ghost-mode players (debug tests, admins).
-- Runs where the zombie is decided (SP, or the MP owner client); a hit on a zombie owned by someone else
-- is sent to its owner (Zombies.command).

require "Hivelight/Core"
require "Hivelight/Config"
require "Hivelight/Zombies"
require "Hivelight/Brain"
local H = Hivelight
local Config, Zombies, Brain = H.Config, H.Zombies, H.Brain

local Wake = {
    SOUND_GAP_MS = 300,         -- the same sound (place and radius) is handled once per this
    MAX_PER_SOUND = 40,         -- zombies woken by one sound at most
    NEAR_CHECK_MS = 1000,
    MATES_RADIUS = 4,
    MATES_MAX = 5,              -- test 14: one push in the police station woke 21 nest-mates
    MUFFLED = 0.5,              -- a wall or floor between the sound and the sleeper halves the range
    LIGHT_CONE_DOT = 0.75,      -- a flashlight's cone: cos of its half angle (about 40 degrees)
    LANTERN_SHARE = 0.5,        -- a light without a cone wakes at this share of the distance
}
H.Wake = Wake

-- SleepDepth: share of a sound's radius that wakes, distance to a player that may wake, chance per second
-- light: share of the light's distance that wakes, lightChance: chance per second at full strength, close by
local DEPTH = {
    { noise = 0.9, near = 3, chance = 0.6, light = 0.9, lightChance = 0.5 },
    { noise = 0.6, near = 2, chance = 0.35, light = 0.6, lightChance = 0.3 },
    { noise = 0.3, near = 1.5, chance = 0.15, light = 0.35, lightChance = 0.12 },
}
local function depth() return DEPTH[Config.get("SleepDepth")] or DEPTH[2] end

-- Sandbox Hearing and Sight (ZombieLore): 1 Pinpoint / Eagle, 2 Normal, 3 Poor, 4 Random, 5 Random between
-- Normal and Poor. The game rolls Random for each zombie and scales an awake zombie's senses by these
-- (42.22: WorldSoundManager.getHearingMultiplier: Pinpoint 3, Poor 0.45; IsoZombie spotting: Eagle 2.5,
-- Poor 0.45). A sleeper gets the same: noise and light reach further or less far, but never beyond the
-- sound's own radius or the light's own distance. A player next to it: the square root (footsteps are
-- heard, but 3 tiles must not become 9).
local HEAR_MUL = { 3.0, 1.0, 0.45 }
local SIGHT_MUL = { 2.5, 1.0, 0.45 }
local function loreOption(name)
    local lore = SandboxVars and SandboxVars.ZombieLore
    return lore and tonumber(lore[name]) or 2
end
-- this zombie's level 1..3; a Random option is rolled once per zombie and kept with it
local function level(zombie, name, field)
    local v = loreOption(name)
    if v ~= 4 and v ~= 5 then return v end
    local d = Zombies.data(zombie)
    if not d[field] then d[field] = v == 4 and (ZombRand(3) + 1) or (ZombRand(2) + 2) end
    return d[field]
end
function Wake.hearing(zombie) return HEAR_MUL[level(zombie, "Hearing", "hearRoll")] or 1 end
function Wake.sight(zombie) return SIGHT_MUL[level(zombie, "Sight", "sightRoll")] or 1 end
-- the largest multiplier any zombie can have now (to pick candidates before rolling for each one)
local function maxMul(t, name)
    local v = loreOption(name)
    if v == 4 then return t[1] end
    if v == 5 then return t[2] end
    return t[v] or 1
end

-- Wake.seeQuiet (debug menu): invisible / ghost players wake sleepers too, to test waking while invisible
Wake.seeQuiet = false
local function quietPlayer(p)
    return not Wake.seeQuiet and (p:isInvisible() or p:isGhostMode())
end

-- Not one queued to leave the world (test 67: woken by the car while it waited in the queue, it stayed
-- and chased; it is gone in a tick or two anyway)
local function sleeper(z)
    return z:isUseless() and not z:isDead() and not H.Hibernate.gone[z] and Zombies.isOwnedHere(z)
        and Brain.isManaged(z)
end

local function wakeOne(zombie, trigger, detail)
    Brain.count("woken: " .. trigger)
    if H.Log.verbose() then H.debug("wake", H.zid(zombie) .. " WOKE (" .. trigger .. ": " .. detail .. ") | " .. H.describe(zombie)) end
    Zombies.wake(zombie, trigger .. " (" .. detail .. ")", trigger)
end

-- Zombies asleep next to this one wake too: in the same building, or close by outdoors.
local function wakeMates(zombie, why)
    local sq = zombie:getCurrentSquare()
    if not sq then return end
    local building = sq:getBuilding()
    local list = getCell():getZombieList()
    local r2 = Wake.MATES_RADIUS ^ 2
    local n = 0
    for i = 0, list:size() - 1 do
        local z = list:get(i)
        if z ~= zombie and sleeper(z) and math.floor(z:getZ()) == math.floor(zombie:getZ()) then
            local zsq = z:getCurrentSquare()
            if zsq and zsq:getBuilding() == building
                and (z:getX() - zombie:getX()) ^ 2 + (z:getY() - zombie:getY()) ^ 2 <= r2 then
                wakeOne(z, "nest-mate", H.zid(zombie) .. " " .. why)
                n = n + 1
                if n >= Wake.MATES_MAX then break end
            end
        end
    end
    if n > 0 then H.debug("wake", H.zid(zombie) .. " woke " .. n .. " nest-mates") end
end

-- Noise -------------------------------------------------------------------------------------------

local lastSound, soundKeys = {}, 0
local lastBySource = setmetatable({}, { __mode = "k" })
-- A car's ordinary sounds (engine 26; a crash or revving 42-97, test 36: sleepers woke ~58 tiles away
-- and walked out to the road at noon) wake no farther than VEHICLE_RADIUS. Horn, alarm and siren are
-- meant to be heard and keep their full radius.
Wake.VEHICLE_RADIUS = 30
local function calls(o, m)
    local okCall, v = pcall(function() return o[m](o) end)
    return okCall and v == true
end
-- Ordinary car sounds wake sleepers only this close, indoors and out (test 43: a car idling 5-8 tiles
-- from two small roadside buildings packed with sleepers woke 43 of them, 14 came out and chased it;
-- test 45, Louisville road: hundreds asleep on the road with every room near full, the engine woke 574
-- of those standing outdoors, up to 275 chased the car at once).
Wake.VEHICLE_SLEEPER_TILES = 4
-- returns the radius and whether it is an ordinary car sound (not horn, alarm or siren)
local function vehicleRadius(source, radius)
    if not radius or not instanceof(source, "BaseVehicle") then return radius, false end
    if calls(source, "isHornSounding") or calls(source, "isAlarmSounding") or calls(source, "isSirening") then
        return radius, false
    end
    if radius <= Wake.VEHICLE_RADIUS then return radius, true end
    Brain.count("vehicle sound: wake radius capped to " .. Wake.VEHICLE_RADIUS)
    return Wake.VEHICLE_RADIUS, true
end

local function onSound(x, y, z, radius, volume, source)
    if not Config.get("Enabled") or not Config.get("WakeOnNoise") or isServer() then return end
    if Brain.paused or not x or not y then return end
    x, y, z = math.floor(x), math.floor(y), math.floor(z or 0)
    local ordinaryCar = false
    if source then
        if instanceof(source, "IsoZombie") or instanceof(source, "IsoWaveSignal") then return end
        if instanceof(source, "IsoPlayer") and quietPlayer(source) then return end
        radius, ordinaryCar = vehicleRadius(source, radius)
    end
    local now = getTimestampMs()
    -- a moving source (a car: test 31 had 64 engine sounds a second, each a new place, every one went
    -- through all 1225 loaded zombies, up to 12 ms a tick) is handled once per SOUND_GAP_MS, unless louder
    if source and not instanceof(source, "IsoPlayer") then
        local last = lastBySource[source]
        if last and now - last.at < Wake.SOUND_GAP_MS and (radius or 0) <= last.radius then return end
        lastBySource[source] = { at = now, radius = radius or 0 }
    end
    local key = tostring(x) .. "," .. tostring(y) .. "," .. tostring(radius)
    if lastSound[key] and now - lastSound[key] < Wake.SOUND_GAP_MS then return end
    -- one key per place: a long drive left thousands of them
    soundKeys = soundKeys + 1
    if soundKeys > 1000 then lastSound, soundKeys = {}, 0 end
    lastSound[key] = now
    local range = (radius or 0) * depth().noise
    -- the farthest any sleeper can hear it (Hearing): candidates are picked within this
    local reach = math.min(radius or 0, range * maxMul(HEAR_MUL, "Hearing"))
    if reach < 1 then return end
    local cell = getCell()
    local list = cell:getZombieList()
    if not source then
        -- a thump on a door or window has no source: a zombie making it is right there (test 12: one
        -- zombie thumping woke its whole house, they went to the noise and thumped too)
        for i = 0, list:size() - 1 do
            local zz = list:get(i)
            if math.abs(zz:getX() - x) <= 2 and math.abs(zz:getY() - y) <= 2
                and string.find(tostring(zz:getCurrentStateName()), "Thump") then
                return
            end
        end
    end
    local soundSq = cell:getGridSquare(x, y, z)
    local soundBuilding = soundSq and soundSq:getBuilding()
    local woken = 0
    for i = 0, list:size() - 1 do
        local zombie = list:get(i)
        local dx, dy = zombie:getX() - x, zombie:getY() - y
        if dx * dx + dy * dy <= reach * reach and sleeper(zombie) then
            local r = math.min(radius, range * Wake.hearing(zombie))
            local zsq = zombie:getCurrentSquare()
            if math.floor(zombie:getZ()) ~= z then r = r * Wake.MUFFLED end
            if zsq and zsq:getBuilding() ~= soundBuilding then r = r * Wake.MUFFLED end
            if ordinaryCar then r = math.min(r, Wake.VEHICLE_SLEEPER_TILES) end
            local dist = math.sqrt(dx * dx + dy * dy)
            -- certain near the source, unlikely at the edge of the range
            if dist <= r and ZombRandFloat(0, 1) < 1 - 0.7 * dist / r then
                local who = source and (instanceof(source, "IsoPlayer") and ("player " .. tostring(source:getUsername()))
                    or tostring(source):gsub("@%x+", "")) or "no source"
                wakeOne(zombie, "noise", string.format("radius %s volume %s at %d,%d,%d, %.0f tiles, %s", tostring(radius),
                    tostring(volume), x, y, z, dist, who))
                -- go and look, without breaking anything on the way (a sound goal makes it thump every door
                -- between it and the noise); if it sees someone the game takes over
                zombie:pathToLocation(x, y, z)
                woken = woken + 1
                if woken >= Wake.MAX_PER_SOUND then break end
            end
        end
    end
    if woken > 0 then
        H.info("wake", string.format("a sound at %d,%d,%d (radius %s) woke %d zombies", x, y, z, tostring(radius), woken))
    end
end
Events.OnWorldSound.Add(H.Perf.wrap("wake noise", onSound))

-- Attacks -----------------------------------------------------------------------------------------

Events.OnHitZombie.Add(function(zombie, attacker)
    if not zombie or not zombie:isUseless() or not Config.get("Enabled") or not Config.get("WakeOnAttack") then return end
    -- not another mod's (test 28: a Bandits bandit, useless as Bandits keeps far bandits, was "woken" 7 times)
    if not Brain.isManaged(zombie) then return end
    local who = instanceof(attacker, "IsoPlayer") and ("player " .. tostring(attacker:getUsername())) or tostring(attacker)
    if Zombies.isOwnedHere(zombie) then
        H.try("Wake.attacked", function()
            wakeOne(zombie, "attacked", "by " .. who)
            wakeMates(zombie, "was attacked")
        end)
    elseif isClient() then
        Zombies.command(zombie, "wake", "attacked")
    end
end)

-- Players close by --------------------------------------------------------------------------------

-- The player's light: nil, or range, cone (bool), strength (0..1). getTorchStrength / getLightDistance /
-- isTorchCone use the synced mpTorch* fields for a remote player, so this works for everyone in MP.
local function lightOf(p, dep)
    if not Config.get("WakeOnLight") then return nil end
    local strength = p:getTorchStrength() or 0
    local dist = p:getLightDistance() or 0
    if strength <= 0 or dist <= 0 then return nil end
    local cone = p:isTorchCone()
    local range = dist * dep.light * (cone and 1 or Wake.LANTERN_SHARE)
    -- the farthest any sleeper can be woken by it (Sight), never beyond the light's own distance
    local most = math.min(cone and dist or dist * Wake.LANTERN_SHARE, range * maxMul(SIGHT_MUL, "Sight"))
    if most < 1 then return nil end
    return range, cone, math.min(1, strength), most
end

-- How far this player's light wakes this zombie (its Sight), or nil
local function lightFor(e, zombie)
    if not e.light then return nil end
    return math.min(e.lightMost, e.light * Wake.sight(zombie))
end

-- Is the zombie lit by this player's light? Returns the distance if it is.
local function litBy(e, zombie, zsq, dist, reach)
    if not reach or dist > reach then return nil end
    if e.cone and dist > 0.5 then
        local fx, fy = e.p:getForwardDirectionX(), e.p:getForwardDirectionY()
        local dx, dy = (zombie:getX() - e.p:getX()) / dist, (zombie:getY() - e.p:getY()) / dist
        if fx * dx + fy * dy < Wake.LIGHT_CONE_DOT then return nil end
    end
    -- the light reaches it: the player sees the square (through a window too), or both in one building
    if e.p:isLocalPlayer() then
        local i = e.p:getPlayerNum()
        if zsq:isCouldSee(i) or zsq:isSeen(i) then return dist end
    end
    if zsq:getBuilding() ~= nil and zsq:getBuilding() == e.building then return dist end
    return nil
end

local lastNear = 0
local function checkNear()
    local now = getTimestampMs()
    if now - lastNear < Wake.NEAR_CHECK_MS then return end
    lastNear = now
    if not Config.get("Enabled") or isServer() or Brain.paused then return end
    local nearOn = Config.get("WakeOnPlayerNear")
    if not nearOn and not Config.get("WakeOnLight") then return end
    local players = {}
    local dep = depth()
    for _, p in ipairs(H.players()) do
        if not quietPlayer(p) and p:getCurrentSquare() then
            local near, chance = dep.near, dep.chance
            if p:isSneaking() then near, chance = near * 0.5, chance * 0.4
            elseif p:isSprinting() then near, chance = near * 2, math.min(1, chance * 2)
            elseif p:isRunning() then near, chance = near * 1.5, math.min(1, chance * 1.5) end
            if not nearOn then near = 0 end
            local light, cone, strength, most = lightOf(p, dep)
            players[#players + 1] = { p = p, near = near, chance = chance, building = p:getCurrentSquare():getBuilding(),
                light = light, lightMost = most, cone = cone, strength = strength,
                reach = math.max(near * math.sqrt(maxMul(HEAR_MUL, "Hearing")), most or 0) }
        end
    end
    if #players == 0 then return end
    local list = getCell():getZombieList()
    for i = 0, list:size() - 1 do
        local zombie = list:get(i)
        if zombie:isUseless() then
            for _, e in ipairs(players) do
                local p = e.p
                local dx, dy = zombie:getX() - p:getX(), zombie:getY() - p:getY()
                local d2 = dx * dx + dy * dy
                if d2 <= e.reach * e.reach and math.floor(zombie:getZ()) == math.floor(p:getZ()) and sleeper(zombie) then
                    local zsq = zombie:getCurrentSquare()
                    local dist = math.sqrt(d2)
                    local woke = false
                    local near = e.near * math.sqrt(Wake.hearing(zombie))
                    if zsq and dist <= near and zsq:getBuilding() == e.building and ZombRandFloat(0, 1) < e.chance then
                        local how = p:isSneaking() and "sneaking" or (p:isSprinting() and "sprinting" or (p:isRunning() and "running" or "walking"))
                        wakeOne(zombie, "player", string.format("%s %s %.1f tiles away", tostring(p:getUsername()), how, dist))
                        wakeMates(zombie, "found by a player")
                        woke = true
                    end
                    -- light: likely close by, unlikely at the edge of its reach
                    local lightReach = not woke and zsq and lightFor(e, zombie)
                    if lightReach and litBy(e, zombie, zsq, dist, lightReach)
                        and ZombRandFloat(0, 1) < dep.lightChance * e.strength * (1 - 0.6 * dist / lightReach) then
                        wakeOne(zombie, "light", string.format("%s's %s, %.1f tiles away (reach %.0f, strength %.2f)",
                            tostring(p:getUsername()), e.cone and "flashlight" or "lantern", dist, lightReach, e.strength))
                        wakeMates(zombie, "woken by a light")
                        woke = true
                    end
                    if woke then break end
                end
            end
        end
    end
end
Events.OnTick.Add(H.Perf.wrap("wake near", checkNear))

local LEVEL_NAMES = { "sharp", "normal", "poor", "random", "random normal/poor" }
Events.OnGameStart.Add(function()
    local hear, sight = loreOption("Hearing"), loreOption("Sight")
    H.info("wake", string.format("sandbox senses: Hearing %s (noise and footsteps wake sleepers up to x%.2f), Sight %s (light up to x%.2f)",
        tostring(LEVEL_NAMES[hear] or hear), maxMul(HEAR_MUL, "Hearing"), tostring(LEVEL_NAMES[sight] or sight), maxMul(SIGHT_MUL, "Sight")))
end)

return Wake
