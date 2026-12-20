---
type: Diagnostic Method
title: A hash you cannot name is still a conflict, and a miss is information
description: Collision detection needs no path dictionary at all. When you do need a name, a hash the base-game table does not know is usually a mod's own resource rather than a lookup failure - and Codeware's dictionary resolved only about 20% of archive entries on one large list, with almost no texture paths in it.
tags: [archive, hashing, dictionary, codeware, wolvenkit, conflicts]
status: stable
generated: { by: "claude", at: "2026-12-20T12:00:00-05:00" }
---

# A hash you cannot name is still a conflict, and a miss is information

**Collision detection needs no dictionary at all.** The same hash appearing in
two archives is a conflict whether or not you can name the file. Prefer working
from collisions when identifying culprits, and reach for path resolution only
when you need to explain *what* is conflicting to a human.

That ordering matters because every dictionary available is incomplete, and
treating a miss as a failure sends the diagnosis somewhere it should not go.

## A miss is a finding, not a gap

A hash table built from the base game covers **the base game**. A hash it does
not know is therefore usually a **mod's own resource** - a depot path the game
never had - rather than a lookup that failed.

Say which of the two you mean. "Unknown hash" and "not a base-game file" lead
somewhere completely different: the first invites more lookup, the second
already answers the question.

A complete base-game table is achievable - one derived from a published
resource-path database covers **99.89% of base-game and EP1 files** for patch
2.51, with no credentials, no other mod installed and no network. At that
coverage, a miss is very strong evidence of mod-authored content.

## A hit is not a file either

The reverse mistake is subtler. A path table built by mining the game's own
files collects every path those files *mention*, and they mention plenty the
game does not ship: cut content, dev-only assets, and the **source** files that
cooked assets were built from (`.glb`, source `.xbm` and `.mlmask`, navmeshes,
foliage). In the database above that is **about 207,000 of 760,000 paths** -
more than a quarter.

So "the table knows this path" and "the game has this file" are different
facts, and only the second answers "is this in the base game". Measured when the
upstream database started separating them (schema 2.0, November 2026): of 20
randomly drawn unshipped paths, **19 resolved as base game** in a table that did
not separate them. Two tools had been reading every hit as "vanilla has this":

- a reference checker passed `.xl` patches aimed at cut entities as patching
  something real, when ArchiveXL would drop them;
- an archive report counted a mod's file sitting at a cut path as *replacing*
  vanilla, when it replaces nothing.

Ask the table two questions, not one: **can I name it**, and **does it ship**.
A path that shipped in an older patch and was removed is the same case - for the
version you are on, it is not there.

## The older dictionaries, and where they stop

Both are incomplete in ways that are not obvious from using them.

- **Codeware's `KnownHashes.txt`** - *only if Codeware is present.* It ships at
  `red4ext\plugins\Codeware\Data\` under the game root, and Codeware is a **mod
  dependency, not part of the game**, so plenty of installs simply do not have
  it. Roughly 127k paths. **On one large mod list it resolved only about 20% of
  archive entries.** Its coverage is mesh, entity and rig heavy: it contains
  **almost no texture paths**, and no scene, questphase or audio paths. A
  *negative* result from it is only meaningful for a path already confirmed to
  be in the dictionary - which for textures is almost never.
- **WolvenKit** ships its own, broader dictionary. Where it is installed,
  extracting an archive and listing the output is the fastest way to see real
  paths.

**Assume neither is available until you have checked.** Neither is required for
collision work, ownership, or "what is in this archive" by hash.

## Answering "which mod owns file X?"

1. Hash the depot path -
   [FNV1a-64, with the traps](/conflicts/rdar-index-is-plain-data).
2. Scan every archive index for that hash.
3. Sort the owners by whatever governs order **on that install**: `modlist.txt`
   position where the file exists, alphabetical where it does not, the manager's
   own list where the manager owns ordering.
4. Earliest wins.

Step 3 is the one that gets skipped. See
[earlier wins, and nothing in the game writes that
list](/conflicts/earlier-wins-and-nothing-in-the-game-writes-the-list) before
assuming which model is in play.
