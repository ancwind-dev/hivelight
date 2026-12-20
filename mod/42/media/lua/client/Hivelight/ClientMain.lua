-- MP client: takes the phase from the server, runs zombie commands the server forwards to us as the
-- zombie's owner. In singleplayer ServerMain does all of this, so this file does nothing there.

if not isClient() then return end

require "Hivelight/Core"
require "Hivelight/State"
require "Hivelight/Net"
require "Hivelight/Zombies"
local H = Hivelight
local Phase, State, Net, Zombies = H.Phase, H.State, H.Net, H.Zombies

local handlers = {}

handlers[Net.PHASE] = function(args)
    Phase.weather = type(args.weatherStart) == "number" and { phase = args.phase, start = args.weatherStart } or nil
    State.set(args.phase, "server")
end

handlers[Net.ZOMBIE] = function(args)
    local zombie = type(args.id) == "number" and Zombies.findByOnlineID(args.id) or nil
    if not zombie then
        H.warn("net", "zombie command " .. tostring(args.action) .. " for zombie#" .. tostring(args.id) .. ": not loaded here")
    elseif not Zombies.isOwnedHere(zombie) then
        H.warn("net", "zombie command " .. tostring(args.action) .. " but we are not the owner (owner changed?) | " .. H.describe(zombie))
    else
        Zombies.apply(zombie, args.action, type(args.why) == "string" and args.why or "from server")
    end
end

handlers[Net.REPORT] = function(args)
    if H.Debug then H.Debug.onServerReport(args) end
end

local function onServerCommand(module, command, args)
    if module ~= Net.MODULE then return end
    H.debug("net", "received " .. tostring(command) .. " " .. (type(args) == "table" and tostring(args.phase or args.action or args.id or "") or ""))
    local handler = handlers[command]
    if handler and type(args) == "table" then H.try("server command " .. command, handler, args) end
end

local function onGameStart()
    H.info("net", "client started, asking the server for the phase")
    sendClientCommand(getPlayer(), Net.MODULE, Net.HELLO, {})
end

Events.OnServerCommand.Add(onServerCommand)
Events.OnGameStart.Add(onGameStart)
