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
-- So Hivelight leaves every zombie alone that Bandits knows as a bandit (API.addZombieFilter). A zombie
-- that becomes a bandit while Hivelight walks it is let go (Zombies homing loop re-checks the filter).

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

H.Compat.define({
    id = "Bandits",
    mods = { "Bandits2", "Bandits" },
    init = function(API)
        API.addZombieFilter("Bandits", function(zombie) return not isBandit(zombie) end)
    end,
})
