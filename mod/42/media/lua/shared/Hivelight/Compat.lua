-- Compatibility modules for other authors' mods.
-- Each integration is one file in lua/<shared|client|server>/Hivelight/Compat/<Name>.lua:
--
--   require "Hivelight/Compat"
--   Hivelight.Compat.define({
--       id = "Bandits",                    -- name for logs
--       mods = { "Bandits", "BanditsB42" },-- runs if ANY of these mod ids is active
--       detect = function() ... end,       -- optional: or if this returns true (a Java mod installed into
--                                          -- the game folder, whose mod id is disabled again after install)
--       init = function(API) ... end,      -- API = Hivelight.API
--   })
--
-- init runs once per Lua state, after every mod's Lua is loaded, and only if a listed mod is active
-- (or detect found it).
-- An error in one integration is logged and does not affect the others. See docs/COMPAT.md.

require "Hivelight/Core"
require "Hivelight/API"
local H = Hivelight

local Compat = { defs = {}, started = false, active = {} }
H.Compat = Compat

-- Mod ids in 42 may be listed with a leading backslash (as in require=\ModId), so check both forms.
function Compat.isModActive(id)
    local mods = getActivatedMods()
    if not mods then return false end
    return mods:contains(id) or mods:contains("\\" .. id)
end

local function found(def)
    for _, modId in ipairs(def.mods or {}) do
        if Compat.isModActive(modId) then return "mod " .. modId end
    end
    if def.detect then
        local ok, yes = pcall(def.detect)
        if ok and yes then return "detected" end
    end
    return nil
end

local function run(def)
    local why = found(def)
    if not why then return end
    if H.try("compat " .. def.id, def.init, H.API) then
        Compat.active[def.id] = true
        H.info("compat", "enabled: " .. def.id .. " (" .. why .. ")")
    end
end

function Compat.define(def)
    if type(def) ~= "table" or type(def.id) ~= "string" or type(def.init) ~= "function" then
        H.warn("compat", "Compat.define: need id and init")
        return
    end
    Compat.defs[#Compat.defs + 1] = def
    if Compat.started then run(def) end   -- file loaded late (e.g. client folder after start)
end

function Compat.start()
    if Compat.started then return end
    Compat.started = true
    for _, def in ipairs(Compat.defs) do run(def) end
end

-- VERIFY (step 0): which of these fire first on a dedicated server in 42.
Events.OnGameBoot.Add(Compat.start)
Events.OnInitGlobalModData.Add(Compat.start)

return Compat
