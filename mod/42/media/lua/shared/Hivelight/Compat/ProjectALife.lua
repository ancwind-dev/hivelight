-- Compatibility: Project A-Life (Workshop 3803984183, mod id ProjectALifeNPCs; checked against 1.5.4, 42.20 files).
-- A-Life NPCs are zombies to the game: every NPC body is an IsoZombie "shell" that A-Life drives. What
-- matters to us:
--   * A-Life sets its shells useless itself (Movement, AIFence, ShellSimulation...). Hivelight reads
--     useless as "asleep": without this module it would wake NPCs on noise, adopt them and walk them into
--     nests. A-Life marks its shells (modData ProjectALifeOwned / ProjectALifeActor, variable ALifeActor)
--     and answers ProjectALife.Interop.isNpc(body): Hivelight leaves every such body alone
--     (API.addZombieFilter);
--   * its horde code (client, ProjectALife.HordeRelations) makes ordinary zombies hunt NPCs: a zombie
--     notices an NPC up to noticeTiles (20) away, a marked gunshot up to 45, and Horde.wake clears useless
--     for it. A Hivelight sleeper inside a house would get up for an NPC walking down the street. Players
--     wake sleepers only right next to them (Wake.lua), so NPCs should too. Horde.think is wrapped: for a
--     Hivelight sleeper it runs only when an NPC is close (SENSE_TILES, or the same building within
--     INSIDE_TILES, same floor); then Hivelight wakes it first ("A-Life NPC close"), so the log says why
--     and it goes back to a nest later. NPC gunshots and cars are vanilla world sounds (addSound): they
--     wake sleepers through Hivelight's noise rules as any shot does;
--   * a sleeper that A-Life wakes some other way (car attack, bite) is caught by Brain ("woken outside
--     Hivelight") and sent back to a nest when its woken time is over.

require "Hivelight/Compat"
local H = Hivelight

local ALife = {
    SENSE_TILES = 4,        -- an NPC this close wakes a sleeper (A-Life's own senseTiles)
    INSIDE_TILES = 8,       -- in the same building, this close
    SCAN_MS = 1000,         -- NPC positions are gathered once per this
}

local function isNpc(zombie)
    local I = ProjectALife and ProjectALife.Interop
    if I and type(I.isNpc) == "function" then
        local ok, npc = pcall(I.isNpc, zombie)
        if ok then return npc == true end
    end
    local md = zombie:getModData()
    if md.ProjectALifeOwned == true or md.ProjectALifeActor == true then return true end
    local v = zombie:getVariableString("ALifeActor")
    return v == "true"
end
ALife.isNpc = isNpc

-- NPC positions, gathered from the cell's zombie list at most once per SCAN_MS
local npcs, scannedAt = {}, -1
local function scan()
    local now = getTimestampMs()
    if now - scannedAt < ALife.SCAN_MS then return npcs end
    scannedAt = now
    npcs = {}
    local list = getCell() and getCell():getZombieList()
    if not list then return npcs end
    for i = 0, list:size() - 1 do
        local z = list:get(i)
        if not z:isDead() and isNpc(z) then
            local sq = z:getCurrentSquare()
            npcs[#npcs + 1] = { x = z:getX(), y = z:getY(), z = math.floor(z:getZ()),
                building = sq and sq:getBuilding() or nil }
        end
    end
    return npcs
end

-- The distance to an NPC close enough to wake this sleeper, or nil
local function closeNpc(zombie)
    local list = scan()
    if #list == 0 then return nil end
    local zx, zy, zz = zombie:getX(), zombie:getY(), math.floor(zombie:getZ())
    local sq = zombie:getCurrentSquare()
    local building = sq and sq:getBuilding() or nil
    for _, n in ipairs(list) do
        if n.z == zz then
            local dx, dy = n.x - zx, n.y - zy
            local d2 = dx * dx + dy * dy
            if d2 <= ALife.SENSE_TILES * ALife.SENSE_TILES
                or (building ~= nil and n.building == building and d2 <= ALife.INSIDE_TILES * ALife.INSIDE_TILES) then
                return math.sqrt(d2), building ~= nil and n.building == building
            end
        end
    end
    return nil
end

local function isSleeper(zombie)
    return zombie:isUseless() and H.Brain ~= nil and H.Brain.isManaged(zombie)
end

local skipped, let = 0, 0
local function wrapHorde(API)
    local horde = ProjectALife and ProjectALife.HordeRelations
    if type(horde) ~= "table" or type(horde.think) ~= "function" then
        H.info("compat", "Project A-Life: no HordeRelations.think here (server side, or A-Life changed): sleepers are not guarded from its hordes")
        return
    end
    if horde.HivelightWrapped then return end
    local think = horde.think
    horde.think = function(zombie, now, cleared)
        local ok, sleeper = pcall(isSleeper, zombie)
        if ok and sleeper then
            local dist, inside = closeNpc(zombie)
            if not dist then
                skipped = skipped + 1
                return
            end
            let = let + 1
            pcall(API.wakeZombie, "ProjectALife", zombie,
                string.format("A-Life NPC close (%.1f tiles%s)", dist, inside and ", same building" or ""))
        end
        return think(zombie, now, cleared)
    end
    horde.HivelightWrapped = true
    H.info("compat", string.format("Project A-Life: its hordes wake Hivelight sleepers only for an NPC within %d tiles (%d in the same building)",
        ALife.SENSE_TILES, ALife.INSIDE_TILES))
end

-- a line in the log every 10 game minutes when the guard did something
local function report()
    if skipped == 0 and let == 0 then return end
    H.debug("compat", string.format("Project A-Life: horde thinks skipped for sleepers %d, let through (NPC close) %d, NPCs seen %d",
        skipped, let, #npcs))
    skipped, let = 0, 0
end

H.Compat.define({
    id = "ProjectALife",
    mods = { "ProjectALifeNPCs" },
    init = function(API)
        API.addZombieFilter("ProjectALife", function(zombie) return not isNpc(zombie) end)
        Events.OnGameStart.Add(function()
            H.try("compat ProjectALife", function() wrapHorde(API) end)
        end)
        Events.EveryTenMinutes.Add(function() H.try("compat ProjectALife report", report) end)
    end,
})

return ALife
