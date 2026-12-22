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
        "WakeOnNoise", "WakeOnAttack", "WakeOnPlayerNear", "WakeOnLight", "SleepDepth", "SitToSleep", "StayInsideAtNight", "DaytimeWanderers", "WeatherAsNight", "BigHives", "Hibernate", "DebugLog" }) do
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

-- Sandbox "Day/Night Zombie Speed Effect" (ZombieLore.ActiveOnly: 1 Both, 2 Night, 3 Day). "Inactive"
-- zombies are slower and tend not to give chase. Day works against Hivelight: the zombies that roam at
-- night would be the sluggish ones. Night only adds to it (the few awake by day are slow too).
local function russian()
    local ok, lang = pcall(function() return tostring(Translator.getLanguage()) end)
    return ok and lang == "RU"
end

function H.activeOnlyNote()
    local lore = SandboxVars and SandboxVars.ZombieLore
    if not lore or tonumber(lore.ActiveOnly) ~= 3 then return nil end
    if russian() then
        return "Hivelight: в песочнице «Активность зомби днём/ночью» стоит «День». Ночью, когда зомби бродят, они будут медленными и почти не будут гнаться. Лучше поставить «Оба»."
    end
    return "Hivelight: sandbox \"Day/Night Zombie Speed Effect\" is set to Day. At night, when zombies roam, they will be slow and rarely give chase. Set it to Both."
end

local function checkActiveOnly()
    local lore = SandboxVars and SandboxVars.ZombieLore
    local v = lore and tonumber(lore.ActiveOnly)
    if v == 3 then
        H.warn("boot", "sandbox ZombieLore.ActiveOnly = Day: zombies are inactive (slow, rarely chase) at night, when Hivelight lets them roam; Both is meant")
        if not isServer() and HaloTextHelper and getPlayer() then
            HaloTextHelper.addBadText(getPlayer(), H.activeOnlyNote())
        end
    elseif v == 2 then
        H.info("boot", "sandbox ZombieLore.ActiveOnly = Night: zombies awake by day (woken ones) are slow too; works with Hivelight")
    end
end
-- Other vanilla settings that change what Hivelight does (logged, no message to the player)
local function sandboxGroup(name)
    local t = SandboxVars and SandboxVars[name]
    if type(t) ~= "table" then return name .. ": none" end
    local keys = {}
    for k, v in pairs(t) do
        if type(v) ~= "table" and type(v) ~= "function" then keys[#keys + 1] = tostring(k) end
    end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. tostring(t[k]) end
    return name .. ": " .. table.concat(parts, ", ")
end
local function checkSandbox()
    -- the player's zombie settings (Sandbox -> Zombies), to read a test with them from the log
    H.info("boot", "sandbox " .. sandboxGroup("ZombieLore"))
    H.info("boot", "sandbox " .. sandboxGroup("ZombieConfig"))
    local endless = H.Phase and H.Phase.endless()
    if endless then
        H.info("boot", "sandbox DayNightCycle = endless " .. endless .. ": the phase stays " .. endless .. " whatever the clock")
    end
end
Events.OnGameStart.Add(function() H.try("check sandbox", checkSandbox) end)
Events.OnServerStarted.Add(function() H.try("check sandbox", checkSandbox) end)
Events.OnGameStart.Add(function() H.try("check ActiveOnly", checkActiveOnly) end)
Events.OnServerStarted.Add(function() H.try("check ActiveOnly", checkActiveOnly) end)
