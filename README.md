# Hivelight

Zombies sleep in their nests during the day and come out onto the streets at night.
For **Project Zomboid Build 42** (42.23+). Tested in singleplayer; the code is written for multiplayer but not tested there yet. Pure Lua, no Java.

Status: preparing the first Workshop release, see [docs/PLAN.md](docs/PLAN.md) and [docs/RELEASE.md](docs/RELEASE.md).

## Layout

```
mod/                      the mod folder as the game sees it (copied by deploy.ps1)
  42/mod.info, poster.png, icon.png
  42/media/sandbox-options.txt
  42/media/lua/shared/Hivelight/   code for both sides: core, phase, API, compat loader, zombie brain
  42/media/lua/server/Hivelight/   authority: phase clock, nests
  42/media/lua/client/Hivelight/   MP client: phase from the server
  42/media/lua/shared/Translate/   EN, RU
  common/                 required by the 42 layout, empty
docs/                     plan, architecture, how to write compatibility modules
workshop/                 workshop.txt (Workshop page, English), description_ru.txt (Russian page text, pasted on Steam by hand), preview.png
tools/LuaCheck.java       Lua check with the game's own compiler: syntax + unknown globals (run by deploy.ps1)
tools/lua-globals.txt     globals the mod may use; anything else fails the check
art/                      the author's poster, icon and Workshop preview (sources, copied into mod/ and workshop/)
tools/make_art.py         old placeholder art; do not run, it overwrites the author's art
deploy.ps1                check Lua, copy to Zomboid\mods (or -Workshop to stage an upload)
```

## Testing

```powershell
.\deploy.ps1
```

Then enable Hivelight in the game's mod list. The log is `Zomboid/mod_storage/hivelight/Hivelight_sp.log`; with the sandbox option **Debug log** (or `-debug`) it is detailed and a new `Hivelight_sp_<time>.log` is written every session.

## For other mod authors

Hivelight has a small, frozen public API (`Hivelight.API`, version 2): read or force the phase, keep your zombies, buildings or squares out, add your own places to sleep, wake or put zombies to sleep, react to zombies sleeping and waking. See [docs/COMPAT.md](docs/COMPAT.md).
