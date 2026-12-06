-- Internal event bus. Hivelight's own modules and other mods (through Hivelight.API) subscribe here.
--
--   Bus.emit(name, ...)   notify every handler; return values are ignored
--   Bus.allow(name, ...)  ask every handler; any handler returning false vetoes (result false)
--
-- Events in use (arguments in brackets):
--   PhaseChanged  (newPhase, oldPhase, source)    both sides
--   ZombieFilter  (zombie)        veto: false = Hivelight leaves this zombie alone entirely
--   SleepVeto     (zombie)        veto: false = this zombie may not fall asleep right now
--   ZombieSleep   (zombie)        a zombie fell asleep
--   ZombieWake    (zombie, reason)
--   PlaceFilter   (square)        veto: false = no instant move onto this square
--   NestFilter    (BuildingDef)   veto: false = this building is never a nest (walking or instant)

require "Hivelight/Core"
local H = Hivelight

local Bus = { handlers = {} }
H.Bus = Bus

-- owner: a short name (usually a mod id) used in error messages and for Bus.offOwner.
function Bus.on(name, fn, owner)
    local list = Bus.handlers[name]
    if not list then
        list = {}
        Bus.handlers[name] = list
    end
    list[#list + 1] = { fn = fn, owner = owner or "?" }
end

function Bus.off(name, fn)
    local list = Bus.handlers[name]
    if not list then return end
    for i = #list, 1, -1 do
        if list[i].fn == fn then table.remove(list, i) end
    end
end

function Bus.emit(name, ...)
    local list = Bus.handlers[name]
    if not list then return end
    for i = 1, #list do
        H.try(name .. " handler of " .. list[i].owner, list[i].fn, ...)
    end
end

function Bus.allow(name, ...)
    local list = Bus.handlers[name]
    if not list then return true end
    for i = 1, #list do
        local ok, result = pcall(list[i].fn, ...)
        if not ok then
            H.warn("bus", name .. " handler of " .. list[i].owner .. ": " .. tostring(result))
        elseif result == false then
            return false
        end
    end
    return true
end

return Bus
