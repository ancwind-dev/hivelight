-- Public API for other mods. FROZEN: every function below keeps its name, arguments and meaning in all
-- later releases; new functions raise API.VERSION (check it before using them). Anything else in the
-- Hivelight table is internal and may change between releases.
--   VERSION 1 (0.1.0): phase, filters, sleep veto, sleep/wake events
--   VERSION 2 (0.6.2): place filter, player arrival, nest filter and providers, wake/sleep/nest commands,
--                      zombie state
--
-- Use from another mod (no hard dependency needed):
--
--   Events.OnGameBoot.Add(function()
--       local HL = Hivelight and Hivelight.API
--       if not HL or HL.VERSION < 1 then return end
--       HL.addZombieFilter("MyMod", function(zombie) return not MyMod.isSpecial(zombie) end)
--   end)
--
-- Every function is described below. A longer guide (in Russian) is docs/COMPAT.md in the source.

require "Hivelight/Core"
require "Hivelight/Bus"
require "Hivelight/Phase"
require "Hivelight/State"
local H = Hivelight
local Bus, Phase, State = H.Bus, H.Phase, H.State

local API = {
    VERSION = 2,
    PHASE = { DAY = Phase.DAY, DUSK = Phase.DUSK, NIGHT = Phase.NIGHT, DAWN = Phase.DAWN },
}
H.API = API

-- Phase --------------------------------------------------------------------------------------------

function API.getPhase() return State.get() end
function API.isNight() return Phase.isNightLike(State.get()) end
function API.isDay() return State.get() == Phase.DAY end

-- fn(newPhase, oldPhase, source)
function API.onPhaseChanged(owner, fn) Bus.on("PhaseChanged", fn, owner) end

-- Force a phase regardless of the clock (blood moon, events, admin tools). nil returns to the clock.
-- Works only on the authority (server / SP); returns false elsewhere.
function API.forcePhase(owner, phase)
    if not H.isAuthority() then return false end
    if phase ~= nil and not Phase.ALL[phase] then return false end
    State.forced, State.forcedBy = phase, phase and owner or nil
    if H.Server then H.Server.refresh("forced by " .. tostring(owner)) end
    return true
end

-- Zombies ------------------------------------------------------------------------------------------

-- fn(zombie) returning false: Hivelight never touches this zombie (NPCs made from zombies, bosses...)
function API.addZombieFilter(owner, fn) Bus.on("ZombieFilter", fn, owner) end

-- fn(zombie) returning false: this zombie stays awake for now (it is checked again later)
function API.addSleepVeto(owner, fn) Bus.on("SleepVeto", fn, owner) end

-- fn(zombie)
function API.onZombieSleep(owner, fn) Bus.on("ZombieSleep", fn, owner) end

-- fn(zombie, reason)  reason: "phase", "noise", "attacked", "player", "light", "nest-mate", or the
-- reason another mod gave API.wakeZombie
function API.onZombieWake(owner, fn) Bus.on("ZombieWake", fn, owner) end

-- Version 2 ----------------------------------------------------------------------------------------

-- fn(square) returning false: Hivelight does not move zombies onto this square instantly (into a nest by
-- day, out to the street by night). Walking zombies are not affected.
function API.addPlaceFilter(owner, fn) Bus.on("PlaceFilter", fn, owner) end

-- A player just arrived somewhere (teleport, spawn chooser): for ms (default 20 s) what they see does not
-- stop instant moves, so the zombies around them get into their nests while the world loads in.
-- Hivelight notices big teleports by itself; call this when you move a player in steps or with a delay.
function API.playerArrived(owner, player, ms) H.arrive(player, "said by " .. tostring(owner), ms) end

-- fn(buildingDef) returning false: this building is never a nest, walking or instant (player bases,
-- trader posts, a mod's safe zones). Asked often: keep it cheap.
function API.addNestFilter(owner, fn) Bus.on("NestFilter", fn, owner) end

-- fn(x, y, z) returning a square, or nil: your own sleeping place for a zombie near (x, y, z) that is
-- moved instantly (caves, camps, sewers). Asked before the buildings. Hivelight still requires the square
-- to be empty, out of every player's sight and not refused by a place filter; a zombie asleep there is
-- left alone until it wakes (also outdoors). Walking zombies still go to buildings.
function API.registerNestProvider(owner, fn) H.Nests.addProvider(owner, fn) end

-- Wake a zombie as stage 2 does (it stays awake at least 90 s and while it chases someone, then goes
-- back to a nest). reason: your text, passed to onZombieWake handlers. Works for any zombie: in MP a
-- zombie owned by another client is sent to its owner. Returns "local" or "server".
function API.wakeZombie(owner, zombie, reason)
    return H.Zombies.command(zombie, "wake", tostring(reason or owner))
end

-- Put a zombie to sleep where it stands / send it walking to the nearest nest. Same routing as wakeZombie.
function API.sleepZombie(owner, zombie) return H.Zombies.command(zombie, "sleep", "API (" .. tostring(owner) .. ")") end
function API.sendToNest(owner, zombie) return H.Zombies.command(zombie, "nest", "API (" .. tostring(owner) .. ")") end

-- What Hivelight is doing with a zombie: "asleep", "walking" (to a nest or out to the street),
-- "woken" (stage 2), "roaming" (night), "awake" (not handled yet), or nil when Hivelight leaves it alone.
function API.getZombieState(zombie)
    if not zombie or not API.isManaged(zombie) then return nil end
    if zombie:isUseless() then return "asleep" end
    if H.Zombies and H.Zombies.homing[zombie] then return "walking" end
    local d = zombie:getModData().Hivelight
    if d and d.wokenUntil then return "woken" end
    if d and (d.state == "roam" or d.state == "wander") then return "roaming" end
    return "awake"
end

function API.isAsleep(zombie) return API.getZombieState(zombie) == "asleep" end

function API.isManaged(zombie) return H.Brain ~= nil and H.Brain.isManaged(zombie) end

return API
