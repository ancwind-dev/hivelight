-- The current phase as this Lua state knows it.
-- Authority (server / SP): set from the clock or from a forced phase (API.forcePhase).
-- MP client: set from the server's "phase" command; until it arrives, the local clock is used.

require "Hivelight/Core"
require "Hivelight/Bus"
require "Hivelight/Phase"
local H = Hivelight
local Bus, Phase = H.Bus, H.Phase

local State = {
    phase = nil,     -- last applied phase
    forced = nil,    -- authority only: phase forced by another mod or an admin, nil = follow the clock
    forcedBy = nil,
}
H.State = State

function State.get()
    return State.phase or Phase.now()
end

-- Returns true if the phase changed.
function State.set(phase, source)
    if not Phase.ALL[phase] then
        H.warn("phase", "ignored unknown phase " .. tostring(phase) .. " from " .. tostring(source))
        return false
    end
    if phase == State.phase then return false end
    local old = State.phase
    State.phase = phase
    local dusk, dawn = Phase.hours()
    H.info("phase", tostring(old) .. " -> " .. phase .. " (source: " .. tostring(source)
        .. string.format(", time %.2f, dusk %.2f, dawn %.2f", getGameTime():getTimeOfDay(), dusk, dawn)
        .. (State.forced and (", forced by " .. tostring(State.forcedBy)) or "") .. ")")
    Bus.emit("PhaseChanged", phase, old, source)
    return true
end

return State
