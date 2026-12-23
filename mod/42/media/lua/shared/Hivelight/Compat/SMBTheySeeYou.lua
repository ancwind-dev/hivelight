-- Compatibility: SMB They SEE You (Workshop 3609311749, mod id SIMBA_TheySEEyou; checked against 1.3.2, files 42.22).
-- It gives sprinters a voice and does not touch the zombies themselves. What matters to us:
--   * a sprinter without a target screams now and then ("presence") and may answer a player's shout. It does
--     not know about sleep: a Hivelight sleeper keeps its sprint walk type, so it would scream from its nest.
--     Each scream is a world sound (addSound, radius 40 by default, no source): Wake.lua would wake the
--     screamer and its housemates, all day long;
--   * who may scream is asked through SMBTheySEEYouCore.isSprinter everywhere (single player, server,
--     answers to shouts). It is wrapped by table assignment: a Hivelight sleeper is no sprinter to it until
--     it wakes. The mod's own files are not changed;
--   * screams of awake sprinters are left as they are, and wake sleepers through the noise rules as any
--     loud sound does.

require "Hivelight/Compat"
local H = Hivelight

local TheySeeYou = {}

local function isSleeper(zombie)
    return zombie:isUseless() and H.Brain ~= nil and H.Brain.isManaged(zombie)
end

local quiet = 0
local function wrap()
    local core = SMBTheySEEYouCore
    if type(core) ~= "table" or type(core.isSprinter) ~= "function" then return false end
    if core.HivelightWrapped then return true end
    local isSprinter = core.isSprinter
    core.isSprinter = function(zombie)
        if not isSprinter(zombie) then return false end
        local ok, sleeper = pcall(isSleeper, zombie)
        if ok and sleeper then
            quiet = quiet + 1
            return false
        end
        return true
    end
    core.HivelightWrapped = true
    H.info("compat", "SMB They SEE You " .. tostring(core.VERSION) .. ": sleeping sprinters do not scream")
    return true
end
TheySeeYou.wrap = wrap

-- a line in the log every 10 game minutes when the guard did something
local function report()
    if quiet == 0 then return end
    H.debug("compat", string.format("SMB They SEE You: sleeping sprinters kept quiet, %d checks", quiet))
    quiet = 0
end

H.Compat.define({
    id = "SMBTheySeeYou",
    mods = { "SIMBA_TheySEEyou" },
    init = function()
        if not wrap() then
            Events.OnGameStart.Add(function()
                H.try("compat SMBTheySeeYou", function()
                    if not wrap() then
                        H.info("compat", "SMB They SEE You has changed (no isSprinter): sleeping sprinters may scream")
                    end
                end)
            end)
        end
        Events.EveryTenMinutes.Add(function() H.try("compat SMBTheySeeYou report", report) end)
    end,
})

return TheySeeYou
