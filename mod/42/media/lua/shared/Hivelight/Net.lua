-- Network command names. Every client <-> server message of the mod goes through module "Hivelight".
--
--   server -> client  phase    { phase = "night", weatherStart }  on change, and as the answer to hello
--   client -> server  hello    {}                                client finished loading, wants the state
--
--   Zombie commands (MP: the server forwards them to the zombie's owner, see docs/RESEARCH.md):
--   client -> server  zombie   { id = onlineID, action = "sleep" | "wake" | "nest" }
--   server -> owner   zombie   same table
--
--   Debug (admins only, checked on the server):
--   client -> server  force    { phase = "night" | "clock" }
--   client -> server  report   { id = onlineID }
--   server -> client  report   { id = onlineID, owner = "username" | "" }

require "Hivelight/Core"
local H = Hivelight

local Net = {
    MODULE = "Hivelight",
    PHASE = "phase",
    HELLO = "hello",
    ZOMBIE = "zombie",
    FORCE = "force",
    REPORT = "report",
}
H.Net = Net

return Net
