-- Debug menu: right click on the world -> Hivelight.
-- Shown in singleplayer when the game runs with -debug OR the sandbox option "Debug log" is on,
-- and in MP to admins (the server checks admin rights again).
-- Every click is logged (category "menu"), so the log shows what the tester did and when.

require "Hivelight/Core"
require "Hivelight/Config"
require "Hivelight/Phase"
require "Hivelight/State"
require "Hivelight/Net"
require "Hivelight/Zombies"
require "Hivelight/Nests"
require "Hivelight/Watch"
require "Hivelight/API"
require "Hivelight/Brain"
require "Hivelight/Wake"
local H = Hivelight
local Config, Phase, State, Net, Zombies, Watch = H.Config, H.Phase, H.State, H.Net, H.Zombies, H.Watch

local Debug = {
    torch = false,
    overlay = false,            -- labels over zombies and a status panel (drawn every frame)
    OVERLAY_TILES = 30,
    AREA_TILES = 15,            -- "zombies around" actions
}
H.Debug = Debug

local function canUse()
    if isClient() then return isAdmin() or getDebug() end
    return getDebug() or Config.get("DebugLog") == true
end

local function say(text)
    local player = getPlayer()
    if player then player:setHaloNote(text) end
end

-- Phase ---------------------------------------------------------------------------------------------

function Debug.phaseText()
    local dusk, dawn = Phase.hours()
    local forced = State.forced and " (forced)" or ""
    return string.format("Phase: %s%s | time %.2f, dusk %.2f, dawn %.2f", tostring(State.get()), forced,
        getGameTime():getTimeOfDay(), dusk, dawn)
end

function Debug.force(phase)
    H.info("menu", "clicked: force phase " .. tostring(phase))
    if isClient() then
        sendClientCommand(getPlayer(), Net.MODULE, Net.FORCE, { phase = phase })
    else
        H.API.forcePhase("debug menu", phase ~= "clock" and phase or nil)
    end
    say("Phase: " .. tostring(phase))
end

-- Zombies -------------------------------------------------------------------------------------------

function Debug.report(zombie)
    H.info("menu", "clicked: report | " .. H.describe(zombie) .. " | decided here " .. tostring(Zombies.isOwnedHere(zombie))
        .. ", hivelight state " .. tostring(Zombies.data(zombie).state)
        .. ", managed by Hivelight " .. tostring(H.Brain.isManaged(zombie)) .. " (false: another mod keeps it, e.g. a bandit)")
    Watch.add(zombie, "report")
    say(H.zid(zombie) .. ": useless=" .. tostring(zombie:isUseless())
        .. ", " .. tostring(zombie:getRealState()))
    if isClient() then
        sendClientCommand(getPlayer(), Net.MODULE, Net.REPORT, { id = zombie:getOnlineID() })
    end
end

function Debug.onServerReport(args)
    local text = "Server: zombie " .. tostring(args.id) .. (args.found and "" or " NOT FOUND") .. ", owner "
        .. (args.owner ~= "" and args.owner or "none") .. ", useless " .. tostring(args.useless)
    H.info("net", text)
    say(text)
end

function Debug.command(zombie, action)
    H.info("menu", "clicked: " .. action .. " | " .. H.describe(zombie))
    local route = Zombies.command(zombie, action, "debug menu")
    say(H.zid(zombie) .. ": " .. action .. " (" .. route .. ")")
end

-- Time jumps (SP): a couple of game minutes before a transition, to watch dusk/dawn without waiting.
function Debug.jumpTo(which)
    local dusk, dawn = Phase.hours()
    local hour = which == "dusk" and dusk or (which == "dawn" and dawn - Config.get("TransitionMinutes") / 60 or 12)
    hour = (hour - 2 / 60) % 24
    H.info("menu", string.format("clicked: time -> %s (%.2f)", which, hour))
    getGameTime():setTimeOfDay(hour)
    say(string.format("Time: %02d:%02d (%s)", math.floor(hour), math.floor((hour % 1) * 60), which))
end

-- Weather (SP): the game's own climate override, as its climate panel sets it, so the rain or fog is also
-- seen. nil: the game decides again.
function Debug.weather(rain, fog)
    H.info("menu", "clicked: weather rain " .. tostring(rain) .. ", fog " .. tostring(fog))
    local cm = getClimateManager()
    for id, v in pairs({ [3] = rain or -1, [5] = fog or -1 }) do    -- ClimateManager.FLOAT_PRECIPITATION_INTENSITY, FLOAT_FOG_INTENSITY
        local f = cm:getClimateFloat(id)
        f:setEnableAdmin(v >= 0)
        if v >= 0 then f:setAdminValue(v) end
    end
    say(rain and "Weather: " .. (rain > 0 and "heavy rain" or fog > 0 and "thick fog" or "clear") or "Weather: the game decides")
end

-- Every zombie within AREA_TILES of the player: an action, and a count of what they were doing.
function Debug.area(action)
    local p = getPlayer()
    if not p then return end
    local list = getCell():getZombieList()
    local n, r2 = 0, Debug.AREA_TILES ^ 2
    for i = list:size() - 1, 0, -1 do
        local z = list:get(i)
        if not z:isDead() and (z:getX() - p:getX()) ^ 2 + (z:getY() - p:getY()) ^ 2 <= r2 then
            n = n + 1
            Zombies.command(z, action, "debug menu (area)")
        end
    end
    H.info("menu", string.format("clicked: %s for %d zombies within %d tiles", action, n, Debug.AREA_TILES))
    say(string.format("%s: %d zombies", action, n))
end

function Debug.selfTest(kind)
    H.info("menu", "clicked: self-test " .. kind)
    H.SelfTest.run(kind)
end

-- The zombie on the clicked square, or the nearest one on the squares around it.
local function zombieAt(worldobjects)
    local center
    for _, obj in ipairs(worldobjects) do
        center = obj:getSquare()
        if center then break end
    end
    if not center then return nil end
    local best, bestDist
    for dx = -1, 1 do
        for dy = -1, 1 do
            local sq = getCell():getGridSquare(center:getX() + dx, center:getY() + dy, center:getZ())
            if sq then
                local objs = sq:getMovingObjects()
                for i = 0, objs:size() - 1 do
                    local o = objs:get(i)
                    if instanceof(o, "IsoZombie") then
                        local d = dx * dx + dy * dy
                        if not bestDist or d < bestDist then best, bestDist = o, d end
                    end
                end
            end
        end
    end
    return best
end

-- Menu ----------------------------------------------------------------------------------------------

local function onFillMenu(playerNum, context, worldobjects, test)
    if test or not canUse() then return end
    local root = context:addOption("Hivelight")
    local menu = ISContextMenu:getNew(context)
    context:addSubMenu(root, menu)

    local info = menu:addOption(Debug.phaseText())
    info.notAvailable = true
    local logInfo = menu:addOption("Log: " .. tostring(H.Log.dir or "") .. tostring(H.Log.name or "(opens when the game starts)"))
    logInfo.notAvailable = true
    if H.Hibernate then
        local hib = menu:addOption((H.Hibernate.enabled() and "" or "(option off) ") .. H.Hibernate.text())
        hib.notAvailable = true
    end
    if H.Refill then
        local refill = menu:addOption(H.Refill.text())
        refill.notAvailable = true
    end
    local me = getSpecificPlayer(playerNum)
    if H.Hives and H.Hives.enabled() and me then
        local hives = menu:addOption(H.Hives.text(me:getX(), me:getY()))
        hives.notAvailable = true
    end
    local note = H.activeOnlyNote and H.activeOnlyNote()
    if note then
        local warnOpt = menu:addOption("WARNING: " .. note)
        warnOpt.notAvailable = true
    end

    menu:addOption("Self-test: ALL (sleep, wake, nest)", "all", Debug.selfTest)
    menu:addOption("Self-test: sleep", "sleep", Debug.selfTest)
    menu:addOption("Self-test: wake", "wake", Debug.selfTest)
    menu:addOption("Self-test: nest", "nest", Debug.selfTest)
    menu:addOption("Self-test: phase cycle (dawn -> sleep, dusk -> street)", "phases", Debug.selfTest)
    menu:addOption("Self-test: API v2 (for other mods)", "api", Debug.selfTest)
    menu:addOption("Self-test: reserve (leaves the world, comes back the same)", "reserve", Debug.selfTest)
    if H.Refill then
        menu:addOption("Refill: cleared buildings are due now (as if 36 game hours passed)", nil, function()
            H.info("menu", "clicked: refill due now")
            say("Hivelight: " .. tostring(H.Refill.debugDueNow()) .. " cleared buildings are due now (by day, unseen)")
        end)
    end

    local auto = menu:addOption("Automation by phase (zombies follow day / night)", nil, function()
        H.info("menu", "clicked: automation " .. (H.Brain.paused and "on" or "off"))
        H.Brain.setPaused(not H.Brain.paused, "debug menu")
        say("Hivelight automation " .. (H.Brain.paused and "OFF" or "ON"))
    end)
    menu:setOptionChecked(auto, not H.Brain.paused)

    -- SP only: the sandbox switch itself, in memory for this session (not saved). Turning it off wakes
    -- the sleepers as Brain meets them, like an existing save with the option off.
    if not isClient() then
        local enabled = Config.get("Enabled")
        local opt = menu:addOption("Sandbox: Enable day/night cycle (this session only)", nil, function()
            SandboxVars.Hivelight = SandboxVars.Hivelight or {}
            SandboxVars.Hivelight.Enabled = not enabled
            H.info("menu", "clicked: sandbox Enabled " .. tostring(not enabled))
            say("Hivelight cycle " .. (enabled and "OFF: sleepers wake up" or "ON"))
        end)
        menu:setOptionChecked(opt, enabled)
    end

    local zombie = zombieAt(worldobjects)
    if zombie then
        menu:addOption("Zombie: report", zombie, Debug.report)
        menu:addOption("Zombie: sleep", zombie, Debug.command, "sleep")
        menu:addOption("Zombie: wake", zombie, Debug.command, "wake")
        menu:addOption("Zombie: go to nest and sleep", zombie, Debug.command, "nest")
    end

    for _, phase in ipairs({ Phase.DAY, Phase.DUSK, Phase.NIGHT, Phase.DAWN }) do
        menu:addOption("Force phase: " .. phase, phase, Debug.force)
    end
    menu:addOption("Follow the clock again", "clock", Debug.force)

    if not isClient() then
        menu:addOption("Time: 2 min before dusk", "dusk", Debug.jumpTo)
        menu:addOption("Time: 2 min before dawn begins", "dawn", Debug.jumpTo)
        menu:addOption("Time: noon", "noon", Debug.jumpTo)
        menu:addOption("Weather: heavy rain", 0.9, Debug.weather, 0)
        menu:addOption("Weather: thick fog", 0, Debug.weather, 0.9)
        menu:addOption("Weather: clear", 0, Debug.weather, 0)
        menu:addOption("Weather: let the game decide", nil, Debug.weather)
    end
    menu:addOption("Zombies within " .. Debug.AREA_TILES .. " tiles: sleep", "sleep", Debug.area)
    menu:addOption("Zombies within " .. Debug.AREA_TILES .. " tiles: wake", "wake", Debug.area)
    menu:addOption("Zombies within " .. Debug.AREA_TILES .. " tiles: go to nest", "nest", Debug.area)
    menu:addOption("Treat me as just arrived (as after a teleport, 20 s)", nil, function()
        H.arrive(getPlayer(), "debug menu")
        say("Arrival: zombies around may be moved in sight for 20 s")
    end)

    local overlay = menu:addOption("Show zombie states on screen", nil, function()
        Debug.overlay = not Debug.overlay
        H.info("menu", "clicked: overlay " .. tostring(Debug.overlay))
    end)
    menu:setOptionChecked(overlay, Debug.overlay)
    local quiet = menu:addOption("Invisible / ghost players wake sleepers too (test waking)", nil, function()
        H.Wake.seeQuiet = not H.Wake.seeQuiet
        H.info("menu", "clicked: wake sees invisible players " .. tostring(H.Wake.seeQuiet))
        say("Waking by invisible players: " .. (H.Wake.seeQuiet and "ON" or "OFF"))
    end)
    menu:setOptionChecked(quiet, H.Wake.seeQuiet)

    local nearest = menu:addOption("Watch the 3 nearest zombies in the log", nil, function()
        Watch.nearest = not Watch.nearest
        H.info("menu", "clicked: watch nearest " .. tostring(Watch.nearest))
    end)
    menu:setOptionChecked(nearest, Watch.nearest)
    local torch = menu:addOption("Log flashlights of all players", nil, function()
        Debug.torch = not Debug.torch
        H.info("menu", "clicked: log flashlights " .. tostring(Debug.torch))
    end)
    menu:setOptionChecked(torch, Debug.torch)
end

Events.OnFillWorldObjectContextMenu.Add(onFillMenu)

-- Probes (verbose log only) ---------------------------------------------------------------------------

-- One line per source and radius a second: test 47 logged 92 875 car sounds (~490 a second, 90% of the
-- log), the engine and its idle sound alternate, so "same as the last one" never matched.
local lastSound, lastBySource, soundKeys = {}, setmetatable({}, { __mode = "k" }), 0
Events.OnWorldSound.Add(function(x, y, z, radius, volume, source)
    if not H.Log.verbose() then return end
    if source and instanceof(source, "IsoWaveSignal") then return end   -- TVs and radios: constant, never wake anyone
    -- zombies' own sounds never wake anyone either (Wake ignores them): a woken crowd made ~100 lines a second
    if source and instanceof(source, "IsoZombie") then return end
    local now = getTimestampMs()
    if source and not instanceof(source, "IsoPlayer") then
        local bySource = lastBySource[source]
        if not bySource then
            bySource = {}
            lastBySource[source] = bySource
        end
        local r = radius or 0
        if bySource[r] and now - bySource[r] < 1000 then return end
        bySource[r] = now
    else
        local key = tostring(x) .. "," .. tostring(y) .. "," .. tostring(radius)
        if lastSound[key] and now - lastSound[key] < 1000 then return end
        soundKeys = soundKeys + 1
        if soundKeys > 500 then lastSound, soundKeys = {}, 0 end
        lastSound[key] = now
    end
    local who = instanceof(source, "IsoPlayer") and ("player " .. tostring(source:getUsername())) or tostring(source)
    H.debug("sound", "at " .. tostring(x) .. "," .. tostring(y) .. "," .. tostring(z) .. " radius " .. tostring(radius)
        .. " volume " .. tostring(volume) .. " source " .. who)
end)

Events.OnHitZombie.Add(function(zombie, attacker, bodyPart, weapon)
    local name = instanceof(attacker, "IsoPlayer") and attacker:getUsername() or tostring(attacker)
    H.debug("hit", "by " .. tostring(name) .. " weapon " .. tostring(weapon and weapon:getType() or "?")
        .. " part " .. tostring(bodyPart) .. " | " .. H.describe(zombie))
    if zombie then Watch.add(zombie, "hit") end
end)

Events.OnZombieDead.Add(function(zombie)
    if zombie and zombie:getModData().Hivelight then
        H.debug("hit", "zombie died | " .. H.describe(zombie))
    end
end)

local torchState, torchTick = {}, 0
Events.OnTick.Add(function()
    if not Debug.torch then return end
    torchTick = torchTick + 1
    if torchTick % 60 ~= 0 then return end
    local players = isClient() and getOnlinePlayers() or IsoPlayer.getPlayers()
    if not players then return end
    for i = 0, players:size() - 1 do
        local p = players:get(i)
        local item = p:getActiveLightItem()
        local text = "light=" .. tostring(item and item:getType() or "none") .. " cone=" .. tostring(p:isTorchCone())
            .. " strength=" .. string.format("%.2f", p:getTorchStrength())
        local key = p:getUsername() or tostring(i)
        if torchState[key] ~= text then
            torchState[key] = text
            H.info("torch", key .. (p:isLocalPlayer() and " (local): " or " (remote): ") .. text)
        end
    end
end)

-- Overlay -------------------------------------------------------------------------------------------
-- A label over every zombie near the player (what Hivelight thinks it is doing) and a status panel in
-- the corner. Labels are worked out 4 times a second, drawn every frame at the zombie's position.

local COLORS = {
    asleep = { 0.45, 0.65, 1.0 }, walking = { 1.0, 0.9, 0.3 }, woken = { 1.0, 0.55, 0.15 },
    chasing = { 1.0, 0.25, 0.25 }, roam = { 0.7, 0.7, 0.7 }, awake = { 1.0, 1.0, 1.0 },
    other = { 0.6, 1.0, 0.6 },      -- another mod's zombie (a bandit): Hivelight does not touch it
}

local function label(z, now)
    local d = z:getModData().Hivelight
    if not H.Brain.isManaged(z) then return "not ours", "other" end
    if z:getTarget() then return "CHASE", "chasing" end
    if z:isUseless() then
        return Zombies.isLying(z) and "zzz (lies)" or Zombies.isSitting(z) and "zzz (sits)" or "zzz", "asleep"
    end
    local h = Zombies.homing[z]
    if h then
        local leg = h.plan and h.plan.legs and h.plan.legs[h.leg]
        return (h.plan.kind == "exit" and "-> street" or "-> nest") .. (leg and (" " .. h.leg .. "/" .. #h.plan.legs) or ""), "walking"
    end
    if d and d.wokenUntil then
        return string.format("woken: %s %.0fs", tostring(d.woken), math.max(0, (d.wokenUntil - now) / 1000)), "woken"
    end
    if d and d.state == "roam" then return "roam", "roam" end
    return "awake (" .. tostring(d and d.state or "new") .. ")", "awake"
end

local shown, panel, lastBuild = {}, {}, 0
local function build()
    local p = getPlayer()
    shown, panel = {}, {}
    if not p then return end
    local now = getTimestampMs()
    local list = getCell():getZombieList()
    local counts = { asleep = 0, walking = 0, woken = 0, chasing = 0, roam = 0, awake = 0, other = 0 }
    local sitting, r2 = 0, Debug.OVERLAY_TILES ^ 2
    for i = 0, list:size() - 1 do
        local z = list:get(i)
        if not z:isDead() then
            local text, kind = label(z, now)
            counts[kind] = counts[kind] + 1
            if kind == "asleep" and Zombies.isSitting(z) then sitting = sitting + 1 end
            if (z:getX() - p:getX()) ^ 2 + (z:getY() - p:getY()) ^ 2 <= r2 and math.floor(z:getZ()) == math.floor(p:getZ()) then
                shown[#shown + 1] = { z = z, text = text, color = COLORS[kind] }
            end
        end
    end
    local gt = getGameTime()
    panel[1] = string.format("Hivelight %s | phase %s%s | %02d:%02d | speed %s%s", H.VERSION, tostring(State.get()),
        State.forced and " (forced)" or (H.Weather and H.Weather.isBad()) and " (weather)" or "", gt:getHour(), gt:getMinutes(), tostring(getGameSpeed()),
        H.Brain.paused and " | AUTOMATION OFF" or "")
    panel[2] = string.format("loaded %d: asleep %d (sit %d), walking %d, woken %d, chasing %d, roam %d, other awake %d, not ours %d",
        list:size(), counts.asleep, sitting, counts.walking, counts.woken, counts.chasing, counts.roam, counts.awake, counts.other)
    panel[3] = H.Perf.lastMs and string.format("mod cost %.2f ms/tick (last 10 s)", H.Perf.lastMs)
        or "mod cost: shown when the debug log is on"
    local extra = {}
    if H.isArriving(p) then extra[#extra + 1] = string.format("ARRIVING %.0fs", (H.arriving[p] - now) / 1000) end
    if H.fastForward() then extra[#extra + 1] = "FAST-FORWARD: all moves instant" end
    if H.Wake.seeQuiet then extra[#extra + 1] = "invisible players wake sleepers" end
    if #extra > 0 then panel[4] = table.concat(extra, " | ") end
end

Events.OnPostUIDraw.Add(function()
    if not Debug.overlay then return end
    local now = getTimestampMs()
    if now - lastBuild >= 250 then
        lastBuild = now
        H.try("debug overlay", build)
    end
    local p = getPlayer()
    if not p then return end
    local tm, num = getTextManager(), p:getPlayerNum()
    for i, line in ipairs(panel) do
        tm:DrawString(UIFont.Small, 20, 60 + (i - 1) * 16, line, 1, 1, 1, 0.9)
    end
    for _, e in ipairs(shown) do
        local z = e.z
        if not z:isDead() then
            local x = isoToScreenX(num, z:getX(), z:getY(), z:getZ() + 0.8)
            local y = isoToScreenY(num, z:getX(), z:getY(), z:getZ() + 0.8)
            tm:DrawStringCentre(UIFont.Small, x, y, e.text, e.color[1], e.color[2], e.color[3], 0.9)
        end
    end
end)

return Debug
