---
type: Diagnostic Method
title: A game patch leaves every archive override serving the file it replaced
description: An archive mod replaces whole files. When a patch changes one of those files, the mod keeps serving its pre-patch copy over CDPR's update, with no error anywhere. A per-version content-hash table finds every such file in one pass; on one 255-archive install it found 10 files changed by 2.51 and 432 by 2.5 still being replaced.
tags: [archive, patch, stale, override, questphase, scene, inkwidget, streamingsector]
status: draft
generated: { by: "claude", at: "2026-12-20T14:00:00-05:00" }
---

# A game patch leaves every archive override serving the file it replaced

An `.archive` mod does not edit a game file. It **replaces** it, whole, by
shipping a file at the same hash. That is fine until a patch changes the
original. From then on the mod serves its **pre-patch copy** over CDPR's
update, and whatever the patch fixed or added in that file is gone. Nothing
logs it: the archive loads, the hash matches, and the game reads the old file
as if it were the new one.

This is a different failure from the ones a patch usually gets blamed for. A
broken native plugin fails loudly at launch (see
[a game patch breaks RED4ext first](/engine/a-game-patch-breaks-red4ext-before-anything-else));
a script that no longer compiles fails loudly at launch. A stale archive
override fails silently, and only in the content that file controls.

## Finding them takes one table and one join

What you need is the **content hash of every base-game file in each game
version**. CDPR stores a SHA1 per entry in every archive index, and VanStorm's
resource-path database publishes it per version (schema 2.0: `files_2310`,
`files_2500`, `files_2510`). Then, for every hash a mod archive ships:

| the hash is... | meaning |
|---|---|
| in the newest version, SHA1 differs from the previous version | **the patch changed a file this mod replaces** |
| in no version | the mod's own file (or a cut path - see [resolving a hash](/conflicts/resolving-a-hash-to-a-path)) |
| in an older version only | the patch removed the file; the mod's copy is now an addition |
| unchanged | safe, as far as patches go |

A hit is a **flag, not a verdict**. 2.5 changed about 180,000 files - a third of
the game - and most of that is recooking that alters bytes without altering
meaning. Two things turn a flag into a lead:

- **The mod predates the patch.** A mod built against 2.5 that overrides a file
  2.5 changed already carries 2.5's version. Compare the archive's own date with
  the patch date before reading anything into a 2.31-to-2.5 change.
- **The file carries logic.** `.questphase`, `.scene`, `.inkwidget`,
  `.streamingsector`, `.ent`, `.app` and `.anims` decide what happens. A stale
  `.xbm` or `.mesh` is a visual difference; a stale quest phase is a quest
  running the previous patch's graph.

## What it found on one install, measured 2026-12-20

255 archives, 18,685 files, game 2.51:

- **10 files changed by 2.51 itself** were still being replaced: five gig
  `.questphase` files by one mod built for 2.5, three apartment-interaction
  `.scene` files by a romance mod built on 2.31, one main-quest scene by a
  bug-fix mod, and the quest-tracker `.inkwidget` by a HUD mod.
- **432 files changed by 2.5** were replaced by mods built before 2.5 - mostly
  textures and body meshes, but also eight HUD `.inkwidget` files (two mods
  replacing the same quickhack widget), weapon `.anims`, five quest
  `.streamingsector` files, and `default_dialogs.questphase`, which every
  conversation passes through.

None of these produce an error line. Each is a place where the install runs
an older game than the one the launcher says it is.

## What to do with a hit

Only the mod author can rebase a whole-file replacement onto the new original,
because only they know which parts of their copy are their edit. So the useful
output is a list per mod - which files, which patch changed them, and whether
any carry logic - to check against the mod's page for a post-patch update. Do
not "fix" it by deleting the override: that removes the mod's change along with
the staleness. Do not assume the stale file is a crash either: it is first a
reason the content it controls may behave like the old patch.
