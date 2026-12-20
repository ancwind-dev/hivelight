-- Day/night phase from the clock. Pure functions apart from Phase.now(), which reads the game.
--
--   DAY    dawn .. dusk                 zombies sleep in nests
--   DUSK   dusk .. dusk + transition    zombies wake up and leave the nests
--   NIGHT  the rest of the night        zombies roam the streets
--   DAWN   dawn - transition .. dawn    zombies head back to a nest

require "Hivelight/Core"
require "Hivelight/Config"
local H = Hivelight
local Config = H.Config

local Phase = {
    DAY = "day",
    DUSK = "dusk",
    NIGHT = "night",
    DAWN = "dawn",
}
Phase.ALL = { day = true, dusk = true, night = true, dawn = true }
H.Phase = Phase

-- Not h % 24: in the game's Lua (Kahlua) % keeps the sign of h like Java does, so -14.5 % 24 is -14.5,
-- which made the night "negative" and reported dusk at 9 in the morning.
local function wrap(h) return h - math.floor(h / 24) * 24 end
Phase.wrap = wrap

-- true if t is in [from, to) on a 24-hour clock; the range may cross midnight
local function within(t, from, to)
    from, to = wrap(from), wrap(to)
    if from == to then return false end
    if from < to then return t >= from and t < to end
    return t >= from or t < to
end

-- t, dusk, dawn: hours 0..24 (fractions allowed); transition: hours
function Phase.compute(t, dusk, dawn, transition)
    t = wrap(t)
    local night = wrap(dawn - dusk)
    local tr = math.min(transition, night / 2)
    if within(t, dusk, dusk + tr) then return Phase.DUSK end
    if within(t, dawn - tr, dawn) then return Phase.DAWN end
    if within(t, dusk, dawn) then return Phase.NIGHT end
    return Phase.DAY
end

local function validHour(h) return type(h) == "number" and h >= 0 and h <= 24 end

-- VERIFY (step 0): the season API in 42.22+. Falls back to the sandbox hours if it fails.
local function seasonHours()
    local ok, dusk, dawn = pcall(function()
        local season = getClimateManager():getSeason()
        return season:getDusk(), season:getDawn()
    end)
    if ok and validHour(dusk) and validHour(dawn) then return dusk, dawn end
    return nil
end

function Phase.hours()
    if Config.get("FollowSeasons") then
        local dusk, dawn = seasonHours()
        if dusk then return dusk, dawn end
    end
    return Config.get("DuskHour"), Config.get("DawnHour")
end

function Phase.hoursToDusk()
    local dusk = Phase.hours()
    return wrap(dusk - getGameTime():getTimeOfDay())
end

-- Sandbox DayNightCycle (1 Normal, 2 Endless Day, 3 Endless Night): the light never changes, the clock
-- goes on. The season then reports dawn = dusk = 0 (42.22, ErosionSeason.setDaylightData), which read as
-- day for ever. Hivelight follows the light: endless night = night, endless day = day, whatever the hours.
function Phase.endless()
    local ok, day, night = pcall(function()
        local gt = getGameTime()
        return gt:isEndlessDay(), gt:isEndlessNight()
    end)
    if not ok then return nil end
    if night then return Phase.NIGHT end
    if day then return Phase.DAY end
    return nil
end

function Phase.now()
    local endless = Phase.endless()
    if endless then return endless end
    local dusk, dawn = Phase.hours()
    return Phase.compute(getGameTime():getTimeOfDay(), dusk, dawn, Config.get("TransitionMinutes") / 60)
end

function Phase.isNightLike(phase) return phase == Phase.DUSK or phase == Phase.NIGHT end

-- A transition the weather made, not the clock: { phase, start } (world age in hours), else nil. Set by the
-- authority (ServerMain) and by MP clients from the server's phase command.
Phase.weather = nil

-- How far we are into a transition phase (DUSK or DAWN), 0..1. Brain spreads zombies over the transition
-- with it. 1 when there is no transition, or the clock is outside it (a forced phase).
function Phase.progress(phase)
    local w = Phase.weather
    if w and w.phase == phase then
        local tr = Config.get("TransitionMinutes") / 60
        if tr <= 0 then return 1 end
        return math.max(0, math.min(1, (getGameTime():getWorldAgeHours() - w.start) / tr))
    end
    return Phase.clockProgress(phase)
end

function Phase.clockProgress(phase)
    local dusk, dawn = Phase.hours()
    local night = wrap(dawn - dusk)
    local tr = math.min(Config.get("TransitionMinutes") / 60, night / 2)
    if tr <= 0 then return 1 end
    local start = (phase == Phase.DUSK) and dusk or (dawn - tr)
    local p = wrap(getGameTime():getTimeOfDay() - start) / tr
    if p > 1 then return 1 end
    return p
end

return Phase
