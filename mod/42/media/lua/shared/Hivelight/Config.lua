-- Sandbox options (media/sandbox-options.txt). In MP the server sends SandboxVars to clients,
-- so both sides read the same values.

require "Hivelight/Core"
local H = Hivelight

local Config = {}
H.Config = Config

-- Used when SandboxVars has no value yet (old save, option added in a newer version).
Config.DEFAULTS = {
    Enabled = true,
    FollowSeasons = true,
    DuskHour = 21,
    DawnHour = 6,
    TransitionMinutes = 60,
    BreakIn = 4,            -- 1 nothing, 2 windows, 3 windows and doors, 4 also barricades
    StartInNests = true,    -- daytime zombies nobody has seen yet are put straight into a nest
    InstantWhenUnseen = true, -- zombies nobody can see are moved instantly instead of walking (any phase)
    WakeOnNoise = true,     -- stage 2: loud sounds wake sleeping zombies
    WakeOnAttack = true,    -- stage 2: a hit wakes the zombie and its nest-mates
    WakeOnLight = true,     -- stage 2: a lit flashlight or lantern shining at a sleeper may wake it
    WakeOnPlayerNear = true,-- stage 2: a player right next to a sleeper may wake it
    SleepDepth = 2,         -- 1 light, 2 normal, 3 deep
    SitToSleep = 40,        -- % of zombies asleep indoors that sit down against a wall
    StayInsideAtNight = 20, -- % of sleepers indoors that sleep through the night instead of going out
    DaytimeWanderers = 0,   -- % of zombies awake at dawn that do not go to sleep that day (roam like at night)
    WeatherAsNight = 1,     -- 1 off, 2 heavy rain or snow, 3 thick fog, 4 both: zombies come out by day (Weather.lua)
    BigHives = false,       -- hospitals, prisons, police stations, malls hold more and draw sleepers from afar (Hives.lua)
    Hibernate = true,       -- by day, zombies with no loaded room near leave the world, back at dusk (Hibernate.lua)
    DebugLog = false,
}

function Config.get(key)
    local sv = SandboxVars and SandboxVars.Hivelight
    local v = sv and sv[key]
    if v == nil then return Config.DEFAULTS[key] end
    return v
end

return Config
