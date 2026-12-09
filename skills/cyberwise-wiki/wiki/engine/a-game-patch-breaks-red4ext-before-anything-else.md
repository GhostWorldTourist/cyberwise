---
type: Engine Mechanic
title: A game patch breaks RED4ext first, and the redscript failure that follows is not about your scripts
description: RED4ext hooks the executable at fixed addresses, so even a hotfix patch can stop it initialising. Every RED4ext plugin then dies with it - Codeware, TweakXL, ArchiveXL, Mod Settings - their script roots are never handed to the compiler, and the launch fails with hundreds of UNRESOLVED errors that look like a broken load order. An offline compile against the new base bundle tells the two apart in seconds.
tags: [red4ext, patch, redscript, compile, codeware, unresolved, update]
status: stable
generated: { by: "claude", at: "2026-12-08T23:30:00-05:00" }
---

# A game patch breaks RED4ext first

**Measured 2026-12-08.** Steam auto-updated the game from 2.50 to **2.51**
(exe 3.0.88.65183). RED4ext 1.31.1 did not initialise: its log was **0 bytes**,
and the upstream issue tracker had the same report ("Detour error code 6").

What followed looked like a load-order disaster:

- no RED4ext plugin loaded - Codeware, TweakXL, ArchiveXL, Mod Settings, and
  everything else under `red4ext\plugins`;
- RED4ext is what hands those plugins' `.reds` roots to the compiler, so the
  launch compile ran **without** them;
- every mod that imports Codeware or uses a Mod Settings annotation failed:
  hundreds of `UNRESOLVED_*` errors, and the popup's guess at a culprit named
  [mods the compiler never saw](/engine/reading-a-redscript-failure).

**No mod change fixes this, and bisecting the list wastes every launch it
takes.** The frameworks have to be rebuilt for the new executable.

## Telling it apart in one step

[Compile offline](/engine/compile-testing-redscript) with the plugin roots
passed explicitly, against the new patch's base bundle. On the measured install
that compile was **clean** - 0 errors, 3 warnings - on 2.51. The scripts were
fine; only the loader was not.

| offline compile | launch compile | cause |
|---|---|---|
| clean | fails, UNRESOLVED everywhere | the loader (RED4ext) - wait for its update |
| fails, same errors | fails | the scripts - the patch changed a signature a mod relies on |

Check RED4ext's own log first: an empty or missing log after a launch is the
fastest signal, and a game version newer than the RED4ext release is the reason.

## Related

- [Compile-testing redscript without inventing the errors yourself](/engine/compile-testing-redscript) - why the plugin roots must be passed
- [A .reds file on disk is not code the game is running](/engine/compiled-script-bundle)
