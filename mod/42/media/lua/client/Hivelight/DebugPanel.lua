-- Debug panel: a window with tabs (state, self-tests, time and weather, zombies, checklist) and its button
-- at the bottom of the game's left column. Shown to the same people as the debug menu (Debug.canUse): with
-- the sandbox option "Debug log", with -debug, or to MP admins. Other players never see it.
-- The window only shows things and calls Debug / SelfTest; every click is logged there.
-- Texts: Translate/*/IG_UI.json, keys IGUI_Hivelight_*. The log stays in English.

require "Hivelight/Debug"
require "Hivelight/SelfTest"
require "ISUI/ISPanel"
require "ISUI/ISButton"
require "ISUI/ISTickBox"
require "ISUI/ISTabPanel"
require "ISUI/ISCollapsableWindow"
local H = Hivelight
local Config, Phase, State, Debug, Test = H.Config, H.Phase, H.State, H.Debug, H.SelfTest

local Panel = {
    window = nil,
    REFRESH_MS = 500,       -- the texts, only while the window is open
    HIVE_MS = 3000,         -- the line about the nearest hive counts zombies in all its rooms
    MIN_WIDTH = 480,
    -- What to look at in this version; texts are IGUI_Hivelight_Check_<id>. An empty list hides the tab.
    -- Only the round being tested now, few steps, in the order to do them. Change it together with every
    -- change that needs a look in the game, and give the tester the same steps in the chat: a list that did
    -- not match confused them twice. New ids each round (the marks are kept by id). Waiting for a later
    -- round: docs/TESTING.md.
    CHECKS = { "111police", "111cellar", "111houses", "111dusk" },
    CHECK_FILE = "checklist.txt",
}
H.DebugPanel = Panel

local FONT = UIFont.Small
local PAD, GAP = 10, 6
local WHITE, GREY, GOOD, BAD, WAIT = { 1, 1, 1 }, { 0.65, 0.65, 0.65 }, { 0.45, 0.9, 0.45 }, { 1, 0.4, 0.35 }, { 1, 0.85, 0.3 }

local function T(key, ...) return getText("IGUI_Hivelight_" .. key, ...) end
local function textWidth(s) return getTextManager():MeasureStringX(FONT, s) end
local function lineHeight() return getTextManager():getFontHeight(FONT) end
local function buttonHeight() return lineHeight() + 8 end

local function wrap(text, width)
    local lines, line, from = {}, "", 1
    while from <= #text do
        local space = string.find(text, " ", from) or #text + 1
        local word = string.sub(text, from, space - 1)
        local longer = line == "" and word or line .. " " .. word
        if line ~= "" and textWidth(longer) > width then
            lines[#lines + 1] = line
            line = word
        else
            line = longer
        end
        from = space + 1
    end
    if line ~= "" or #lines == 0 then lines[#lines + 1] = line end
    return lines
end

-- Checklist -----------------------------------------------------------------------------------------
-- Marks are kept in the mod's own folder, not in the save: one round of checks takes several new games.

local marks = nil       -- id -> "ok" / "bad"

local function storage()
    if type(getModStorage) ~= "function" then return nil end
    return getModStorage("Hivelight")
end

local function loadMarks()
    marks = {}
    H.try("checklist load", function()
        local s = storage()
        if not s or not s:exists(Panel.CHECK_FILE) then return end
        local r = s:reader(Panel.CHECK_FILE)
        if not r then return end
        local line = r:readLine()
        while line do
            local eq = string.find(line, "=")
            if eq then
                local v = string.sub(line, eq + 1)
                if v == "ok" or v == "bad" then marks[string.sub(line, 1, eq - 1)] = v end
            end
            line = r:readLine()
        end
        r:close()
    end)
end

local function saveMarks()
    H.try("checklist save", function()
        local s = storage()
        local w = s and s:writer(Panel.CHECK_FILE)
        if not w then return end
        for _, id in ipairs(Panel.CHECKS) do
            if marks[id] then w:writeln(id .. "=" .. marks[id]) end
        end
        w:close()
    end)
end

function Panel.checked(id)
    if not marks then loadMarks() end
    return marks[id]
end

-- The same button again takes the mark back.
function Panel.check(id, value)
    local new = value
    if Panel.checked(id) == value then new = nil end
    marks[id] = new
    H.info("check", id .. ": " .. (new == "ok" and "WORKS" or new == "bad" and "WRONG" or "mark taken back") .. " | " .. Debug.phaseText())
    saveMarks()
end

-- Texts of the state tab ----------------------------------------------------------------------------

local function hhmm(h)
    local m = math.floor(Phase.wrap(h) * 60 + 0.5)
    return string.format("%02d:%02d", math.floor(m / 60) % 24, m % 60)
end

local function onOff(v) return T(v and "On" or "Off") end

local function phaseRow()
    local text = T("Phase_" .. tostring(State.get()))
    if State.forced then text = text .. " (" .. T("Forced") .. ")"
    elseif H.Weather and H.Weather.isBad() then text = text .. " (" .. T("ByWeather") .. ")" end
    return { T("RowPhase"), text, State.forced and WAIT or nil }
end

-- What happens next and when: a tester should not have to count game minutes, or guess why nothing happens.
local function nextRow()
    local function row(key, minutes, color)
        return { T("RowNext"), T(key, minutes and string.format("%.0f", math.ceil(minutes))), color }
    end
    if State.forced then return row("NextForced", nil, WAIT) end
    if Phase.endless() then return row("NextEndless") end
    local w = Phase.weather
    if w then
        return row(w.phase == Phase.DUSK and "NextNight" or "NextDay",
            (1 - Phase.progress(w.phase)) * Config.get("TransitionMinutes"))
    end
    local what, minutes = H.Weather.waiting()
    local clock = Phase.now()
    if what == "dusk" then return row("NextDusk") end
    if what == "bad" and clock == Phase.DAY then return row("NextOut", minutes) end
    if what == "clear" and clock == Phase.DAY then return row("NextHome", minutes) end
    if H.Weather.isBad() and not Phase.isNightLike(clock) then return row("NextStorm") end
    return row("NextClock")
end

local function timeRow()
    local dusk, dawn = Phase.hours()
    return { T("RowTime"), T("Time", hhmm(getGameTime():getTimeOfDay()), hhmm(dusk), hhmm(dawn)) }
end

local WEATHER_MODES = { "WeatherOff", "WeatherRain", "WeatherFog", "WeatherBoth" }
local function weatherRow()
    local rain, fog = H.Weather.read()
    -- test 84: heavy rain and nobody came out, the option was off; say it where the rain is switched on
    local mode = WEATHER_MODES[H.Weather.mode()] or "WeatherOff"
    return { T("RowWeather"), T("Weather", string.format("%.2f", rain), string.format("%.2f", fog)) .. " " .. T(mode),
        mode == "WeatherOff" and (rain >= H.Weather.RAIN_ON or fog >= H.Weather.FOG_ON) and WAIT or nil }
end

local hiveText, hiveAt = nil, 0
local function hiveRow()
    if not H.Hives or not H.Hives.enabled() then return { T("RowHive"), T("OptionOff") } end
    local now, p = getTimestampMs(), getPlayer()
    if p and (not hiveText or now - hiveAt >= Panel.HIVE_MS) then
        hiveAt = now
        local h = H.Hives.near(p:getX(), p:getY())[1]
        if h then
            local inside, norm = H.Nests.hiveCount(h.def)
            hiveText = T("Hive", T("Hive_" .. h.kind), string.format("%.0f", h.d), tostring(inside), tostring(norm))
                .. (H.Hives.draws(h.def) and "" or " " .. T("HiveQuiet"))
        else
            hiveText = T("HiveNone", tostring(H.Hives.RADIUS))
        end
    end
    return { T("RowHive"), hiveText or "-" }
end

-- What the mod noticed itself (Oddities.lua): how many cases, which, and where the newest one was.
local function oddRows()
    local session, total = H.Oddities.totals()
    if session == 0 then return { { T("RowOdd"), total == 0 and T("No") or T("OddNone", tostring(total)), GOOD } } end
    local kinds = {}
    for _, kind in ipairs(H.Oddities.KINDS) do
        local n = H.Oddities.session[kind]
        if n then kinds[#kinds + 1] = T("Odd_" .. kind) .. " " .. n end
    end
    local last = H.Oddities.last
    return { { T("RowOdd"), T("Odd", tostring(session), tostring(total)) .. ": " .. table.concat(kinds, ", "), WAIT },
        { T("RowOddLast"), T("OddLast", last.when, T("Odd_" .. last.kind), last.x .. "," .. last.y), WAIT } }
end

local function stateRows()
    local c = Debug.census()
    local rows = { phaseRow(), timeRow(), weatherRow() }
    local function add(label, text, color) rows[#rows + 1] = { T(label), text, color } end
    if not Config.get("Enabled") then add("RowMod", T("ModOff"), BAD)
    elseif H.Brain.paused then add("RowMod", T("AutomationOff"), WAIT) end
    local note = H.activeOnlyNote and H.activeOnlyNote()      -- a sandbox option of the game works against the mod
    if note then add("RowWarning", tostring(note), BAD) end
    add("RowZombies", T("Zombies", tostring(c.loaded), tostring(c.asleep), tostring(c.sitting))
        .. " " .. T("Zombies2", tostring(c.roam), tostring(c.walking), tostring(c.woken), tostring(c.chasing))
        .. " " .. T("Zombies3", tostring(c.awake), tostring(c.other)))
    if H.Hibernate then add("RowReserve", H.Hibernate.enabled() and tostring(H.Hibernate.count()) or T("OptionOff")) end
    if H.Refill then
        local _, withDeaths, died, bases = H.Refill.counts()
        add("RowRefill", T("Refill", tostring(withDeaths), tostring(died), tostring(bases)))
    end
    rows[#rows + 1] = hiveRow()
    add("RowOptions", T("Options", onOff(Config.get("BigHives")), tostring(Config.get("DaytimeWanderers")),
        tostring(Config.get("StayInsideAtNight"))))
    add("RowCost", H.Perf.lastShare and T("Cost", string.format("%.1f", H.Perf.lastShare), string.format("%.2f", H.Perf.lastMs))
        or T("CostNone"))
    local n, where = 0, {}
    for place, count in pairs(H.errorCounts()) do
        n = n + count
        where[#where + 1] = place .. " " .. count
    end
    table.sort(where)
    add("RowErrors", n == 0 and T("No") or n .. ": " .. table.concat(where, ", "), n == 0 and GOOD or BAD)
    if H.Oddities then
        for _, row in ipairs(oddRows()) do rows[#rows + 1] = row end
    end
    add("RowLog", tostring(H.Log.name or "-"))
    return rows
end

local function testResult(kind)
    if Test.running and Test.kind == kind then
        return T("TestRunning", string.format("%.0f", (getTimestampMs() - Test.startedAt) / 1000)), WAIT
    end
    local o = Test.outcomes[kind]
    if not o then return T("TestNever"), GREY end
    if o.none then return T("TestNone", tostring(Test.RADIUS)), WAIT end
    if o.aborted then return T("TestAborted"), BAD end
    if o.ok then return T("TestPass", o.text), GOOD end
    return T("TestFail", o.text), BAD
end

-- Tabs ----------------------------------------------------------------------------------------------
-- Rows of a tab, top to bottom:
--   { "rows", fn, lines }            label and value lines; lines: room kept for them
--   { "head", key }  { "note", key }
--   { "buttons", { key, fn, arg, arg2 }, ... }   side by side, the same width
--   { "test", key, kind }            a button and how the test ended
--   { "tick", key, switch }          a switch of Debug.switches
--   { "check", id }                  an entry of the checklist

local function tabs()
    local sp = not isClient()
    local time = {
        { "rows", function() return { phaseRow(), nextRow(), timeRow(), weatherRow() } end, 6 },
        { "head", "HeadPhase" },
        { "buttons", { "Phase_dawn", Debug.force, Phase.DAWN }, { "Phase_day", Debug.force, Phase.DAY },
            { "Phase_dusk", Debug.force, Phase.DUSK }, { "Phase_night", Debug.force, Phase.NIGHT } },
        { "buttons", { "FollowClock", Debug.force, "clock" } },
    }
    local zombies = {
        { "head", "HeadAround" },
        { "buttons", { "AreaSleep", Debug.area, "sleep" }, { "AreaWake", Debug.area, "wake" }, { "AreaNest", Debug.area, "nest" } },
        { "note", "AroundNote" },
        { "head", "HeadShow" },
        { "tick", "SwitchOverlay", "overlay" },
        { "tick", "SwitchMap", "map" },
        { "tick", "SwitchNearest", "nearest" },
        { "tick", "SwitchTorch", "torch" },
        { "head", "HeadBehaviour" },
        { "tick", "SwitchAutomation", "automation" },
    }
    if sp then
        time[#time + 1] = { "head", "HeadJump" }
        time[#time + 1] = { "buttons", { "JumpDawn", Debug.jumpTo, "dawn" }, { "JumpNoon", Debug.jumpTo, "noon" }, { "JumpDusk", Debug.jumpTo, "dusk" } }
        time[#time + 1] = { "head", "HeadWeather" }
        time[#time + 1] = { "buttons", { "SetRain", Debug.weather, 0.9, 0 }, { "SetFog", Debug.weather, 0, 0.9 }, { "SetClear", Debug.weather, 0, 0 } }
        time[#time + 1] = { "buttons", { "SetGame", Debug.weather } }
        time[#time + 1] = { "note", "WeatherNote" }
        zombies[#zombies + 1] = { "tick", "SwitchEnabled", "enabled" }
    end
    zombies[#zombies + 1] = { "tick", "SwitchQuiet", "quiet" }
    zombies[#zombies + 1] = { "buttons", { "Arrive", Debug.arriveMe } }
    if H.Refill then zombies[#zombies + 1] = { "buttons", { "RefillNow", Debug.refillNow } } end

    local out = {
        { "TabState", { { "rows", stateRows, 20 } } },
        { "TabTests", {
            { "note", "TestsNote" },
            { "test", "TestAll", "all" }, { "test", "TestSleep", "sleep" }, { "test", "TestWake", "wake" },
            { "test", "TestNest", "nest" }, { "test", "TestPhases", "phases" }, { "test", "TestApi", "api" },
            { "test", "TestReserve", "reserve" },
        } },
        { "TabTime", time },
        { "TabZombies", zombies },
    }
    if #Panel.CHECKS > 0 then
        local list = { { "note", "ChecksNote" } }
        for _, id in ipairs(Panel.CHECKS) do list[#list + 1] = { "check", id } end
        list[#list + 1] = { "buttons", { "Mark", Debug.mark } }
        out[#out + 1] = { "TabChecks", list }
    end
    return out
end

-- Views ---------------------------------------------------------------------------------------------

local View = ISPanel:derive("HivelightDebugView")

function View:label(text, x, y, color) self.labels[#self.labels + 1] = { text, x, y, color or WHITE } end

function View:button(title, x, y, w, onclick)
    local b = ISButton:new(x, y, w, buttonHeight(), title, self, function() H.try("debug panel", onclick) self.nextRefresh = 0 end)
    b:initialise()
    b:instantiate()
    self:addChild(b)
    return b
end

-- Every row type: builds itself at y in the width w and returns the y below it.
local build = {}

function build.head(v, row, y, w)
    v:label(T(row[2]), PAD, y + 4, WAIT)
    return y + lineHeight() + 4
end

function build.note(v, row, y, w)
    for _, line in ipairs(wrap(T(row[2]), w)) do
        v:label(line, PAD, y, GREY)
        y = y + lineHeight()
    end
    return y
end

function build.buttons(v, row, y, w)
    local n = #row - 1
    local bw = math.floor((w - (n - 1) * GAP) / n)
    for i = 1, n do
        local b = row[i + 1]
        v:button(T(b[1]), PAD + (i - 1) * (bw + GAP), y, bw, function() b[2](b[3], b[4]) end)
    end
    return y + buttonHeight()
end

function build.test(v, row, y, w)
    v:button(T(row[2]), PAD, y, v.testWidth, function()
        if not Test.running then Debug.selfTest(row[3]) end
    end)
    v.live[#v.live + 1] = { x = PAD + v.testWidth + GAP * 2, y = y + 4, get = function() return testResult(row[3]) end }
    return y + buttonHeight()
end

function build.tick(v, row, y, w)
    local switch = Debug.switches[row[3]]
    local box = ISTickBox:new(PAD, y, w, lineHeight(), "", v, function() H.try("debug panel", switch.flip) end)
    box:initialise()
    box:instantiate()
    box:addOption(T(row[2]))
    v:addChild(box)
    v.ticks[#v.ticks + 1] = { box = box, get = switch.get }
    return y + lineHeight()
end

function build.check(v, row, y, w)
    local id = row[2]
    local ok, bad = T("CheckOk"), T("CheckBad")
    local bw = math.max(textWidth(ok), textWidth(bad)) + 16
    local lines = wrap(T("Check_" .. id), w - 2 * (bw + GAP) - GAP)
    local entry = { id = id, lines = {} }
    for i, line in ipairs(lines) do
        v:label(line, PAD, y + (i - 1) * lineHeight(), { 1, 1, 1 })
        entry.lines[i] = v.labels[#v.labels]
    end
    entry.ok = v:button(ok, PAD + w - 2 * bw - GAP, y, bw, function() Panel.check(id, "ok") end)
    entry.bad = v:button(bad, PAD + w - bw, y, bw, function() Panel.check(id, "bad") end)
    v.checks[#v.checks + 1] = entry
    return y + math.max(#lines * lineHeight(), buttonHeight())
end

function build.rows(v, row, y, w)
    v.rows, v.rowsY = row[2], y
    return y + row[3] * lineHeight()
end

local function paint(button, color)
    if color then
        button:setBackgroundRGBA(color[1], color[2], color[3], 0.35)
        button:setBorderRGBA(color[1], color[2], color[3], 1)
    else
        button:setBackgroundRGBA(0, 0, 0, 1)
        button:setBorderRGBA(0.7, 0.7, 0.7, 1)
    end
end

function View:refresh()
    self.drawn = {}
    if self.rows then
        local y, valueX = self.rowsY, PAD
        local rows = self.rows()
        for _, r in ipairs(rows) do valueX = math.max(valueX, PAD + textWidth(r[1]) + PAD * 2) end
        for _, r in ipairs(rows) do
            self.drawn[#self.drawn + 1] = { r[1], PAD, y, GREY }
            for _, line in ipairs(wrap(r[2], self.width - valueX - PAD)) do
                self.drawn[#self.drawn + 1] = { line, valueX, y, r[3] or WHITE }
                y = y + lineHeight()
            end
        end
    end
    for _, l in ipairs(self.live) do
        local text, color = l.get()
        self.drawn[#self.drawn + 1] = { text, l.x, l.y, color }
    end
    for _, t in ipairs(self.ticks) do t.box.selected[1] = t.get() == true end
    for _, c in ipairs(self.checks) do
        local mark = Panel.checked(c.id)
        paint(c.ok, mark == "ok" and GOOD or nil)
        paint(c.bad, mark == "bad" and BAD or nil)
        for _, line in ipairs(c.lines) do line[4] = mark == "ok" and GOOD or mark == "bad" and BAD or WHITE end
    end
end

function View:prerender()
    local now = getTimestampMs()
    if now >= self.nextRefresh then
        self.nextRefresh = now + Panel.REFRESH_MS
        H.try("debug panel texts", self.refresh, self)
    end
end

function View:render()
    for _, l in ipairs(self.labels) do self:drawText(l[1], l[2], l[3], l[4][1], l[4][2], l[4][3], 1, FONT) end
    for _, l in ipairs(self.drawn) do self:drawText(l[1], l[2], l[3], l[4][1], l[4][2], l[4][3], 1, FONT) end
end

function View:new(width)
    local o = ISPanel.new(self, 0, 0, width, 10)
    o.background = false
    o.labels, o.drawn, o.live, o.ticks, o.checks, o.nextRefresh = {}, {}, {}, {}, {}, 0
    return o
end

-- Window --------------------------------------------------------------------------------------------

-- The width every button row, test and switch needs in this language and font size.
local function neededWidth(list)
    local w, test, tabWidth = Panel.MIN_WIDTH, 0, 0
    for _, tab in ipairs(list) do
        tabWidth = tabWidth + textWidth(T(tab[1])) + 22
        for _, row in ipairs(tab[2]) do
            if row[1] == "buttons" then
                local widest = 0
                for i = 2, #row do widest = math.max(widest, textWidth(T(row[i][1])) + 16) end
                w = math.max(w, (#row - 1) * (widest + GAP))
            elseif row[1] == "test" then
                test = math.max(test, textWidth(T(row[2])) + 16)
            elseif row[1] == "tick" then
                w = math.max(w, textWidth(T(row[2])) + lineHeight() + 12)
            end
        end
    end
    local result = math.max(textWidth(T("TestNone", "25")), textWidth(T("TestFail", "sleep 8/8, wake 8/8, nest 8/8")))
    return math.max(w, math.max(test + GAP * 2 + result, tabWidth)), test
end

local function create()
    local list = tabs()
    local inner, testWidth = neededWidth(list)
    local width = inner + 2 * PAD
    local window = ISCollapsableWindow:new(110, 90, width, 100)
    window:initialise()
    window:setTitle("Hivelight " .. H.VERSION)
    window:setResizable(false)
    window:instantiate()
    local top = window:titleBarHeight()
    local tabPanel = ISTabPanel:new(0, top, width, 100)
    tabPanel:initialise()
    tabPanel:setEqualTabWidth(false)
    window:addChild(tabPanel)
    local height = 0
    for _, tab in ipairs(list) do
        local view = View:new(width)
        view:initialise()
        view:instantiate()
        view.testWidth = testWidth
        local y = PAD
        for _, row in ipairs(tab[2]) do y = build[row[1]](view, row, y, inner) + GAP end
        view:setHeight(y + PAD - GAP)
        height = math.max(height, view:getHeight())
        tabPanel:addView(T(tab[1]), view)
    end
    for _, v in ipairs(tabPanel.viewList) do v.view:setHeight(height) end
    tabPanel:setHeight(tabPanel.tabHeight + height)
    window:setHeight(top + tabPanel:getHeight())
    window.tabPanel = tabPanel
    window:addToUIManager()
    -- keep it on the screen (large fonts)
    local core = getCore()
    window:setX(math.max(0, math.min(window:getX(), core:getScreenWidth() - width)))
    window:setY(math.max(0, math.min(window:getY(), core:getScreenHeight() - window:getHeight())))
    return window
end

function Panel.isOpen() return Panel.window ~= nil and Panel.window:getIsVisible() end

function Panel.open()
    if not Debug.canUse() then return end
    H.try("debug panel open", function()
        if not Panel.window then Panel.window = create() end
        Panel.window:setVisible(true)
        Panel.window:bringToTop()
    end)
end

function Panel.toggle()
    if Panel.isOpen() then Panel.window:setVisible(false) else Panel.open() end
end

-- The button in the game's left column ----------------------------------------------------------------
-- Looked at once a second instead of patching the column: the game builds it anew when the player respawns
-- or changes its size, the right to see the button can come later (MP admin), and other mods add theirs.

local column, button, nextLook = nil, nil, 0

local function addButton(eq)
    local model = eq.invBtn
    if not model then return end
    local bottom = 0
    for _, child in pairs(eq:getChildren()) do
        if child.Type == "ISButton" then bottom = math.max(bottom, child:getBottom()) end
    end
    local w, h = model:getWidth(), model:getHeight()
    local b = ISButton:new(0, bottom + 15, w, h, "", Panel, Panel.toggle)
    b:setImage(getTexture("media/ui/Hivelight_Panel.png"))
    b:forceImageSize(h, h)
    b:initialise()
    b:instantiate()
    b:setDisplayBackground(false)
    b:ignoreWidthChange()
    b:ignoreHeightChange()
    eq:addChild(b)
    eq:addMouseOverToolTipItem(b, T("PanelTooltip"))
    eq:shrinkWrap()
    column, button = eq, b
end

local function look()
    local data = getPlayerData(0)
    local eq = data and data.equipped
    if not eq then return end
    local allowed = Debug.canUse()
    if eq ~= column then
        column, button = nil, nil
        if allowed then addButton(eq) end
    end
    if button then
        button:setVisible(allowed)
        local light = Panel.isOpen() and 1 or 0.65
        button:setTextureRGBA(light, light, light, 1)
    end
    if not allowed and Panel.isOpen() then Panel.window:setVisible(false) end
end

Events.OnTick.Add(function()
    local now = getTimestampMs()
    if now < nextLook then return end
    nextLook = now + 1000
    H.try("debug panel button", look)
end)

return Panel
