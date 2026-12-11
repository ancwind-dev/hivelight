<!-- Comment for https://github.com/xD3I/PZ_Optimization/issues/86 (copy everything below the line) -->
---

Still happening on the newest release, **b42.22.2-20261128-1554-52286a9f** (the one the update check calls up to date), so the 2026-11-28 builds did not fix it. Twice in one evening (2026-12-11), single player.

- Game: Build 42.22.2 (3d39148846), Windows 11 (build 26100), NVIDIA 621.47
- pzopt: 52286a9f, installed with install.ps1 on 2026-12-09, Java agent
- Options: all defaults (`parallel=true workers=4`, `entityUpdateParallel=true`, `entityUpdateLuaReplay=true`)
- Mods: one Lua mod (Hivelight: zombies sleep in buildings by day). It never dresses zombies and never touches HumanVisual / outfits; the traces below are vanilla dressing code + pzopt only.

**Run 1: the game thread itself threw, in the inline phase, and the game dropped to the main menu.** The worker-failure fallback ("batching off") never got a chance, because the exception was not on a worker:

```
ERROR: General      f:88235> IngameState.updateInternal> Exception thrown
	java.lang.IndexOutOfBoundsException: Index 1 out of bounds for length 1 at Preconditions.outOfBounds(null:-1).
	Stack trace:
		java.base/java.util.ArrayList.get(Unknown Source)
		zombie.core.skinnedmodel.visual.HumanVisual.addClothingItem(HumanVisual.java:931)
		zombie.core.skinnedmodel.visual.HumanVisual.dressInOutfit(HumanVisual.java:717)
		zombie.core.skinnedmodel.visual.HumanVisual.dressInNamedOutfit(HumanVisual.java:637)
		zombie.characters.IsoZombie.dressInNamedOutfit(IsoZombie.java:5215)
		zombie.PersistentOutfits.applyOutfit(PersistentOutfits.java:319)
		zombie.PersistentOutfits.ApplyOutfit(PersistentOutfits.java:304)
		zombie.PersistentOutfits.dressInOutfit(PersistentOutfits.java:393)
		zombie.characters.IsoZombie.dressInPersistentOutfitID(IsoZombie.java:5229)
		zombie.characters.IsoGameCharacter.dressInPersistentOutfit(IsoGameCharacter.java:2105)
		zombie.characters.ZombiesZoneDefinition.dressInRandomOutfit(ZombiesZoneDefinition.java:163)
		zombie.characters.IsoZombie.dressInRandomOutfit(IsoZombie.java:5200)
		zombie.core.skinnedmodel.ModelManager.dressInRandomOutfit(ModelManager.java:553)
		zombie.characters.IsoZombie.getOutfitName(IsoZombie.java:6204)
		zombie.characters.IsoZombie.updateInternal(IsoZombie.java:3761)
		zombie.characters.IsoZombie.update(IsoZombie.java:3737)
		pzopt.UpdateBatch.runInlinePhase(UpdateBatch.java:1573)
		zombie.MovingObjectUpdateScheduler.pzoptUpdate(MovingObjectUpdateScheduler.java:299)
		zombie.MovingObjectUpdateScheduler.update(MovingObjectUpdateScheduler.java:252)
		zombie.iso.IsoCell.ProcessObjects(IsoCell.java:2662)
		...
		zombie.gameStates.IngameState.updateInternal(IngameState.java:1550)
```

That was on foot, about 7 minutes into the session, not while driving: new zombies being dressed lazily on their first update (`getOutfitName` -> `dressInRandomOutfit`) are enough.

**Run 2 (after restarting): the same race on a worker, caught, batching switched off:**

```
WARN : General      f:18513 at Log.warn > [pzopt] entityUpdateParallel: an entity update failed on a worker, batching off: java.lang.IndexOutOfBoundsException: Index 0 out of bounds for length 0
	at java.base/java.util.ArrayList.get(Unknown Source)
	at zombie.core.skinnedmodel.visual.HumanVisual.addClothingItem(HumanVisual.java:931)
	at zombie.core.skinnedmodel.visual.HumanVisual.addClothingItem(HumanVisual.java:852)
	at zombie.characters.UnderwearDefinition.addRandomUnderwear(UnderwearDefinition.java:119)
	at zombie.characters.IsoZombie.dressInNamedOutfit(IsoZombie.java:5213)
	at zombie.PersistentOutfits.applyOutfit(PersistentOutfits.java:319)
	...
	at zombie.characters.IsoZombie.getOutfitName(IsoZombie.java:6204)
	at zombie.characters.IsoZombie.updateInternal(IsoZombie.java:3761)
	at zombie.characters.IsoZombie.update(IsoZombie.java:3737)
	at pzopt.UpdateBatch.flightTask(UpdateBatch.java:1137)
	at pzopt.UpdateBatch.lambda$dispatchCombined$0(UpdateBatch.java:1450)
	at pzopt.FrameBatch$Batch.work(FrameBatch.java:136)
	at pzopt.FrameBatch.workerLoop(FrameBatch.java:685)
```

So the inline phase on the game thread races with the workers too, not only worker against worker: a fix that only serialises the workers (or only catches worker failures) would still leave run 1. Two ideas, in case they help:

- keep a zombie that is not dressed yet (whatever makes `getOutfitName()` dress it in `updateInternal`) out of the batch, like the other `pzoptBatchSafe` exclusions, so it is dressed on the game thread while no worker runs; or
- make `HumanVisual`'s static scratch list (`itemVisualLocations`) per-thread / local in the override.

Workaround meanwhile: `entityUpdateParallel=false` in the PZ OPTIMIZATION menu.
