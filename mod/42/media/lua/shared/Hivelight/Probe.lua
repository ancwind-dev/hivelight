-- Step 0 probe: logs when the startup events fire on this side (SP, client, dedicated server), and the
-- settings that matter for Hivelight, so every log file says what game it came from.

require "Hivelight/Core"
require "Hivelight/Config"
local H = Hivelight

local started = getTimestampMs()

local function mark(name)
    return function()
        H.info("boot", "event " .. name .. " on " .. H.side() .. " after " .. tostring(getTimestampMs() - started) .. " ms")
    end
end

for _, name in ipairs({ "OnGameBoot", "OnInitGlobalModData", "OnServerStarted", "OnGameStart" }) do
    if Events[name] then Events[name].Add(mark(name)) end
end

local function describeGame()
    local sv = SandboxVars or {}
    local lore = sv.ZombieLore or {}
    local parts = {
        "Hivelight " .. H.VERSION,
        "side " .. H.side(),
        "debug " .. tostring(getDebug()),
        "verbose log " .. tostring(H.Log.verbose()),
        "game speed " .. tostring(getGameSpeed()),
    }
    for _, key in ipairs({ "Enabled", "FollowSeasons", "DuskHour", "DawnHour", "TransitionMinutes", "BreakIn", "StartInNests", "InstantWhenUnseen",
        "WakeOnNoise", "WakeOnAttack", "WakeOnPlayerNear", "WakeOnLight", "SleepDepth", "SitToSleep", "StayInsideAtNight", "DebugLog" }) do
        parts[#parts + 1] = key .. "=" .. tostring(H.Config.get(key))
    end
    parts[#parts + 1] = "ZombieLore.ActiveOnly=" .. tostring(lore.ActiveOnly)
    parts[#parts + 1] = "ZombieLore.Speed=" .. tostring(lore.Speed)
    parts[#parts + 1] = "ZombieLore.Hearing=" .. tostring(lore.Hearing)
    parts[#parts + 1] = "ZombieLore.Sight=" .. tostring(lore.Sight)
    -- population: Hivelight must work with any of these (test with high values too)
    local zc = sv.ZombieConfig or {}
    parts[#parts + 1] = "Zombies=" .. tostring(sv.Zombies)
    parts[#parts + 1] = "ZombieConfig.PopulationMultiplier=" .. tostring(zc.PopulationMultiplier)
    parts[#parts + 1] = "PopulationPeakMultiplier=" .. tostring(zc.PopulationPeakMultiplier)
    parts[#parts + 1] = "RespawnHours=" .. tostring(zc.RespawnHours)
    local mods = getActivatedMods()
    if mods then
        local list = {}
        for i = 0, mods:size() - 1 do list[#list + 1] = tostring(mods:get(i)) end
        parts[#parts + 1] = "mods: " .. table.concat(list, ", ")
    end
    H.info("boot", table.concat(parts, " | "))
end

Events.OnGameStart.Add(describeGame)
Events.OnServerStarted.Add(describeGame)
