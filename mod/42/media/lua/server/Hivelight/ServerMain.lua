-- Authority side (dedicated server, host, singleplayer): decides the phase and tells clients,
-- forwards zombie commands to the zombie's owner. MP clients load this folder too, hence the guard.

if isClient() then return end

require "Hivelight/Core"
require "Hivelight/Config"
require "Hivelight/Phase"
require "Hivelight/State"
require "Hivelight/Weather"
require "Hivelight/Net"
require "Hivelight/Zombies"
require "Hivelight/API"
local H = Hivelight
local Config, Phase, State, Net, Zombies = H.Config, H.Phase, H.State, H.Net, H.Zombies

local Server = {}
H.Server = Server

local function sendPhase(player)
    if not isServer() then return end   -- SP: nobody to tell
    local args = { phase = State.phase, weatherStart = Phase.weather and Phase.weather.start or nil }
    if player then
        H.debug("net", "send phase " .. tostring(State.phase) .. " to " .. tostring(player:getUsername()))
        sendServerCommand(player, Net.MODULE, Net.PHASE, args)
    else
        H.debug("net", "send phase " .. tostring(State.phase) .. " to everyone")
        sendServerCommand(Net.MODULE, Net.PHASE, args)
    end
end

local lastHeartbeatHour = nil

function Server.refresh(source)
    if not Config.get("Enabled") then return end
    local clock = Phase.now()
    local phase, start = H.Weather.apply(clock)
    if State.forced then phase, start = State.forced, nil end
    Phase.weather = start and { phase = phase, start = start } or nil
    if not State.forced and phase ~= clock then source = "weather: " .. H.Weather.text() end
    if State.set(phase, source or "clock") then sendPhase(nil) end

    local hour = getGameTime():getHour()
    if hour ~= lastHeartbeatHour then
        lastHeartbeatHour = hour
        local dusk, dawn = Phase.hours()
        H.debug("phase", string.format("heartbeat: phase %s, time %.2f, dusk %.2f, dawn %.2f, forced %s, game speed %d, %s%s",
            tostring(State.phase), getGameTime():getTimeOfDay(), dusk, dawn, tostring(State.forced), getGameSpeed(),
            H.Weather.text(), H.Weather.isBad() and " (counts as night)" or ""))
    end
end

function Server.isAdmin(player)
    local ok, level = pcall(function() return player:getAccessLevel() end)
    return ok and level ~= nil and level ~= "" and string.lower(level) ~= "none"
end

local function zombieFrom(args)
    if type(args.id) ~= "number" then return nil end
    return Zombies.findByOnlineID(args.id)
end

-- Forward a zombie command to whoever simulates the zombie.
local function onZombieCommand(player, args)
    local zombie = zombieFrom(args)
    if not zombie then
        H.warn("net", "zombie command " .. tostring(args.action) .. ": zombie#" .. tostring(args.id) .. " not found on server")
        return
    end
    local owner = zombie:getOwnerPlayer()
    if owner then
        H.info("net", "forward " .. tostring(args.action) .. " from " .. player:getUsername() .. " to owner "
            .. owner:getUsername() .. " | " .. H.describe(zombie))
        sendServerCommand(owner, Net.MODULE, Net.ZOMBIE, args)
    else
        H.info("net", tostring(args.action) .. " from " .. player:getUsername() .. ": zombie has no owner, applying on server")
        Zombies.apply(zombie, args.action, "server, no owner")
    end
end

local handlers = {}

handlers[Net.HELLO] = function(player, args)
    H.info("net", "hello from " .. player:getUsername())
    if not State.phase then Server.refresh("hello") end
    sendPhase(player)
end

handlers[Net.ZOMBIE] = function(player, args)
    -- for now only the debug menu sends this; real wake-ups (hits, noise) will come in step 2
    if Server.isAdmin(player) then
        onZombieCommand(player, args)
    else
        H.warn("net", "zombie command from non-admin " .. player:getUsername() .. " ignored")
    end
end

handlers[Net.FORCE] = function(player, args)
    if not Server.isAdmin(player) then
        H.warn("net", "force phase from non-admin " .. player:getUsername() .. " ignored")
        return
    end
    H.info("phase", "admin " .. player:getUsername() .. " forces " .. tostring(args.phase))
    H.API.forcePhase("admin " .. player:getUsername(), args.phase ~= "clock" and args.phase or nil)
end

handlers[Net.REPORT] = function(player, args)
    if not Server.isAdmin(player) then return end
    local zombie = zombieFrom(args)
    local owner = zombie and zombie:getOwnerPlayer()
    H.info("net", "report for " .. player:getUsername() .. ": " .. (zombie and H.describe(zombie) or "not found")
        .. ", owner " .. (owner and owner:getUsername() or "none"))
    sendServerCommand(player, Net.MODULE, Net.REPORT, {
        id = args.id,
        found = zombie ~= nil,
        owner = owner and owner:getUsername() or "",
        useless = zombie ~= nil and zombie:isUseless(),
    })
end

local function onClientCommand(module, command, player, args)
    if module ~= Net.MODULE then return end
    H.debug("net", "received " .. tostring(command) .. " from " .. tostring(player:getUsername()))
    local handler = handlers[command]
    if handler and type(args) == "table" then H.try("command " .. command, handler, player, args) end
end

Events.EveryOneMinute.Add(function() Server.refresh("clock") end)
Events.OnGameStart.Add(function() Server.refresh("start") end)          -- SP / host
Events.OnServerStarted.Add(function() Server.refresh("start") end)      -- dedicated server
Events.OnClientCommand.Add(onClientCommand)

return Server
