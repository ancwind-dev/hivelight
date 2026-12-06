-- Compatibility: Bandits (Workshop 3836431352 "Bandits V2", mod id Bandits2; checked against its 42.22 files).
-- Bandits are zombies to the game: an IsoZombie that Bandits drives with its own brain. What matters to us:
--   * it uses setUseless itself: a bandit far from players is set useless ("not updated by this mod"),
--     seated bandits too. Hivelight reads useless as "asleep": without this module it would take
--     bandits for sleepers, wake them on noise, adopt them and move them into nests;
--   * a bandit is known by its brain in modData (BanditBrain.Get = modData.brain), by the animation
--     variable "Bandit" once it is dressed (Bandit.Banditize), and before that by its entry in the
--     cluster data the server fills when it spawns one (GetBanditClusterData(id)[id]). Its bodies wear
--     "Naked*" outfits that only Bandits uses;
--   * a bandit can turn back into a zombie (Bandit.Zombify): then it is ours again.
--   * it also clears useless on EVERY ordinary zombie it updates (BanditUpdate.lua UpdateZombies:
--     "Recycle brain and handle useless state", on each OnZombieUpdate, unless the zombie is down, getting
--     up or bumped). Test 23: every standing sleeper woke within a second of being put to sleep, only
--     the sitting ones slept on, and the streets filled up in daytime.
-- So Hivelight leaves every zombie alone that Bandits knows as a bandit (API.addZombieFilter). A zombie
-- that becomes a bandit while Hivelight walks it is let go (Zombies homing loop re-checks the filter).
-- And our own OnZombieUpdate handler, added after Bandits' (at OnGameBoot, Bandits adds its handler when
-- its file loads), puts the flag back on our sleepers in the same update. OnZombieUpdate runs after the
-- zombie's own update, so the zombie never runs a frame awake. Brain catches what slips through
-- (a sleeper with the flag off that stands still is put back to sleep, one that chases is woken).

require "Hivelight/Compat"
local H = Hivelight

local function inClusters(zombie)
    if type(GetBanditClusterData) ~= "function" or type(BanditUtils) ~= "table"
        or type(BanditUtils.GetZombieID) ~= "function" then
        return false
    end
    local ok, id = pcall(BanditUtils.GetZombieID, zombie)
    if not ok or id == nil then return false end
    local ok2, data = pcall(GetBanditClusterData, id)
    return ok2 and type(data) == "table" and data[id] ~= nil
end

local function isBandit(zombie)
    if zombie:getVariableBoolean("Bandit") then return true end
    local md = zombie:getModData()
    if md.brain ~= nil or md.isDeadBandit then return true end
    local outfit = zombie:getOutfitName()
    if outfit and string.sub(outfit, 1, 5) == "Naked" then return true end
    return inClusters(zombie)
end

-- Our sleepers whose flag Bandits cleared: put it back. was[zombie] is the flag as this handler last
-- left it, so our data is read only when the flag went from on to off since the last update.
local was, restored = {}, 0
local function keepAsleep(zombie)
    local useless = zombie:isUseless()
    if useless then
        if not was[zombie] then was[zombie] = true end
        return
    end
    if not was[zombie] then return end
    was[zombie] = nil
    local d = zombie:getModData().Hivelight
    -- Hivelight wakes and walks a zombie by setting its state first; standUpFirst clears the flag on purpose
    if type(d) ~= "table" or d.state ~= "sleep" or d.standUntil or zombie:isDead() or zombie:getTarget() then return end
    if not H.Brain or not H.Brain.isManaged(zombie) then return end
    zombie:setUseless(true)
    was[zombie] = true
    restored = restored + 1
end

H.Compat.define({
    id = "Bandits",
    mods = { "Bandits2", "Bandits" },
    init = function(API)
        API.addZombieFilter("Bandits", function(zombie) return not isBandit(zombie) end)
        if not isServer() then
            Events.OnZombieUpdate.Add(keepAsleep)
            Events.EveryTenMinutes.Add(function()
                if restored > 0 then
                    H.debug("compat", "Bandits cleared the sleep flag of our sleepers, set again " .. restored .. " times")
                    restored = 0
                end
            end)
        end
    end,
})
