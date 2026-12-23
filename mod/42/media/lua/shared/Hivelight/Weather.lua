-- Heavy weather as night (sandbox WeatherAsNight, 2026-12-20, off by default): while a long heavy rain
-- (or snow) or a thick fog lasts, zombies come out by day; when it clears they go back to bed.
-- It only changes the phase, with the same four steps as the clock, so Brain, the reserve and the logs work
-- as on any evening: by day bad weather gives DUSK for TransitionMinutes, then NIGHT; clearing gives DAWN
-- for TransitionMinutes, then DAY. Bad weather at dawn keeps the night going. It never makes a day of a night.
--
-- Decided on the authority only (server / SP); MP clients get the phase and the start of the transition
-- from it. The state is saved with the world: a reload in a storm does not start the transition again.

require "Hivelight/Core"
require "Hivelight/Config"
require "Hivelight/Phase"
local H = Hivelight
local Config, Phase = H.Config, H.Phase

local Weather = {
    -- Intensities 0..1, as the game gives them. Two levels and two waits: a storm's rain goes up and down
    -- for hours, zombies must not run in and out with it.
    RAIN_ON = 0.5, RAIN_OFF = 0.3,
    FOG_ON = 0.6, FOG_OFF = 0.4,
    ON_HOURS = 0.25,        -- game hours it has to last before zombies come out
    OFF_HOURS = 0.5,        -- game hours it has to stay clear before they go back
}
H.Weather = Weather

local OFF, RAIN, FOG = 1, 2, 3      -- 4: both

local pending = nil     -- since when (world age, hours) the weather asks for the other state

local function store() return ModData.getOrCreate("Hivelight_Weather") end

-- precipitation (rain or snow), fog
function Weather.read()
    local cm = getClimateManager()
    if not cm then return 0, 0 end
    return cm:getPrecipitationIntensity(), cm:getFogIntensity()
end

function Weather.mode() return Config.get("WeatherAsNight") or OFF end

function Weather.text()
    local rain, fog = Weather.read()
    return string.format("rain/snow %.2f, fog %.2f", rain, fog)
end

function Weather.isBad()
    return ModData.exists("Hivelight_Weather") and store().bad == true
end

-- What the weather is about to do, for the debug panel: "bad" (zombies come out) or "clear" (they go back)
-- and the game minutes left; "dusk": it is clear, but they stay out as the dusk is near. nil: nothing, or
-- an MP client (the server decides).
function Weather.waiting()
    if not pending or Weather.mode() == OFF then return nil end
    local bad = Weather.isBad()
    if bad and Phase.now() == Phase.DAY and Phase.hoursToDusk() < Config.get("TransitionMinutes") / 60 + 1 then return "dusk" end
    local left = (bad and Weather.OFF_HOURS or Weather.ON_HOURS) - (getGameTime():getWorldAgeHours() - pending)
    return bad and "clear" or "bad", math.max(0, left * 60)
end

local function flip(s, bad, clock, now, tr, why)
    pending = nil
    s.bad = bad
    if bad then
        s.clearAt = nil
        -- the part of the way out that is already behind: by day none, at dusk as much as the clock says
        local done = 1
        if clock == Phase.DAY then done = 0 elseif clock == Phase.DUSK then done = Phase.clockProgress(clock) end
        s.badAt = now - done * tr
    else
        s.badAt = nil
        s.clearAt = clock == Phase.DAY and now or nil   -- at any other hour the clock takes over
    end
    H.info("weather", (bad and "BAD weather, like night (" or "weather CLEARED (") .. why .. ", " .. Weather.text()
        .. "), clock phase " .. clock)
end

local function watch(s, clock, now, tr)
    local mode = Weather.mode()
    if mode == OFF then
        if s.bad then flip(s, false, clock, now, tr, "option turned off") end
        return
    end
    local rain, fog = Weather.read()
    if mode == RAIN then fog = 0 elseif mode == FOG then rain = 0 end
    local asks
    if s.bad then
        asks = rain < Weather.RAIN_OFF and fog < Weather.FOG_OFF
    else
        asks = rain >= Weather.RAIN_ON or fog >= Weather.FOG_ON
    end
    if not asks then
        pending = nil
        return
    end
    if not pending or pending > now then pending = now end      -- > now: the time was set back
    -- cleared shortly before dusk: nobody goes home only to come out again
    if s.bad and clock == Phase.DAY and Phase.hoursToDusk() < tr + 1 then return end
    if now - pending >= (s.bad and Weather.OFF_HOURS or Weather.ON_HOURS) then
        flip(s, not s.bad, clock, now, tr, s.bad and "long enough clear" or rain >= fog and "rain or snow" or "fog")
    end
end

-- The phase with the weather taken into account. Returns the phase and, for a transition the weather made,
-- when it started (world age, hours).
function Weather.apply(clock)
    if Weather.mode() == OFF and not ModData.exists("Hivelight_Weather") then return clock end
    local s = store()
    local now = getGameTime():getWorldAgeHours()
    local tr = Config.get("TransitionMinutes") / 60
    watch(s, clock, now, tr)
    if Phase.endless() then return clock end    -- endless day or night: the sandbox has decided
    if s.bad then
        local start = math.min(s.badAt or now, now)
        if now - start >= tr then return Phase.NIGHT end
        return Phase.DUSK, start
    end
    if s.clearAt and clock == Phase.DAY and now >= s.clearAt and now - s.clearAt < tr then
        return Phase.DAWN, s.clearAt
    end
    s.clearAt = nil
    return clock
end

return Weather
