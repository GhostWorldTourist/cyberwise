---
type: Conflict Mechanic
title: There are four load orders, and only one of them is in modlist.txt
description: The archive layer, the .xl layer, the tweak layer and the script layer each decide who wins by a different rule - filename, file position, read order, compile order. A mod that sorts last in one layer can sort first in another, and "load order" said without naming the layer is ambiguous enough to produce wrong answers.
tags: [load-order, archivexl, tweakxl, redscript, conflicts, precedence]
status: stable
generated: { by: "claude", at: "2026-09-17T04:10:00-04:00" }
---

# There are four load orders, and only one of them is in modlist.txt

"Load order" is spoken as if an install had one. It has **four**, they are
decided by four unrelated rules, and a mod can sit at the top of one and the
bottom of another at the same time.

| layer | what it decides | order is set by | who wins |
|---|---|---|---|
| `.archive` | which mod's copy of a resource is used | position in `archive\pc\mod\modlist.txt` | **earliest** entry |
| `.xl` (ArchiveXL) | sector patches, resource patches, appearance additions | **case-insensitive filename**, ignoring modlist entirely | applied in that order |
| `.yaml` / `.tweak` (TweakXL) | TweakDB records and properties | the order TweakXL reads files | **last write** to a property |
| `.reds` (redscript) | method bodies and wrap chains | compile order | **last compiled is outermost** |

Three consequences worth holding onto, each of which has produced a wrong answer
in practice.

## `zzz_` means different things in different layers

Popular advice says prefix a mod `zzz_` so it "loads last and wins". Whether that
helps depends entirely on which layer you are in:

- **Archive layer: it makes things worse.** Earliest wins, so sorting last loses.
  See [the load-order rule is backwards from most guides](/conflicts/an-archive-that-contributes-nothing).
- **Tweak layer: it works, and it is the standard fix.** A `zzz_` folder reads
  last, so its `!append` lands after somebody's bare assignment has wiped the
  array.
- **Script layer: it works, but for a different reason** - last compiled is
  outermost, so a `zzz_` wrap runs *first* and can call inward.

## Sorting last inside your own mod does nothing about another mod

A measured example. ChipwareExpansion ships `zzz_vendors.yaml`, which correctly
sorts last **within ChipwareExpansion** - and the mod still lands at read
position **158** overall. EconomyPunk's vendor file reads at **406** and
bare-assigns the same arrays, so every ChipwareExpansion append is erased
anyway.

The `zzz_` prefix orders you against your own files. Only a `zzz_` **folder**
near the end of the whole tree orders you against everybody else's.

## The `.xl` layer ignores modlist.txt completely

This is the one that surprises people who have internalised the archive rule,
and it is easy to verify on any install: the ArchiveXL log's `Loading "..."`
lines, in order, are exactly a case-insensitive sort of the filenames.

Measured 2026-09-17 on a 383-`.xl` install: the loaded sequence matched the
sorted sequence exactly, while the corresponding `modlist.txt` positions of the
first five ran **683, 509, absent, 239, 240** - not monotonic, and one of them
had no archive in the list at all.

That last detail matters on its own: **an `.xl` can be live with no archive
entry.** One mod on that install (`TheNullifier`) ships only an `.xl` and a
`.reds`, so a load-order report flagged its `modlist.txt` line as "listed but
missing" while the mod was actively editing sectors. The archive tooling cannot
see the `.xl` layer.

## How to answer an ordering question correctly

Name the layer first, then read that layer's own record. Every layer publishes
one:

- archives - `modlist.txt`
- `.xl` - the ArchiveXL log's `Loading` and `Applying changes from` lines
- tweaks - the TweakXL log's `Reading "..."` lines
- scripts - the redscript log's compiled-file list

**Read the log rather than deriving the order.** The rules above are true as
measured, but a log is the order that actually ran, and it costs nothing to
open. Two of the three audits that produced this article found the log
contradicting a reasonable-sounding assumption.

## Related

- [An archive that contributes nothing](/conflicts/an-archive-that-contributes-nothing) - the archive layer's earliest-wins rule
- [ArchiveXL resource patching](/engine/archivexl-resource-patching) - what an `.xl` can declare
- [TweakXL records are last-wins](/authoring/tweakxl-records-are-last-wins) - the tweak layer's write semantics
- [An annotation target is resolved in the global scope only](/engine/annotation-targets-resolve-globally) - the script layer's scoping
