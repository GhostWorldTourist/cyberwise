---
type: Engine Mechanic
title: In an .xl, position decides whether a path must exist
description: The same missing resource path is a broken mod in one slot, an optional compatibility target in another, and a required feature in a third. A scan that lifts paths out without tracking which block they sit in reports hundreds of faults on an install that has three.
tags: [archivexl, resource-patch, link, dependencies, diagnosis, tooling]
status: stable
generated: { by: "claude", at: "2026-09-17T05:00:00-04:00" }
---

# In an `.xl`, position decides whether a path must exist

"Does this resource path exist?" looks like a question with one answer. In an
ArchiveXL sidecar it has **three**, decided entirely by where the path sits:

```yaml
resource:
  patch:
    didicall\tiurina.ent:                 # KEY   - MUST exist (the mod's own file)
      - base\...\q105_yakuza_customer_female.ent   # VALUE - optional target
    2bt\meshes\t0_001_wa_body__judy.mesh:
      - base\characters\main_npc\judy\t0_001_wa_body__judy.mesh
      - base\hyst_judy\body\t0_001_wa_body__judy.mesh   # absent, and fine
  link:
    ...\ebb\pubic_2.mesh:                 # KEY   - MUST exist
      - ...\angel\pubic_2.mesh            # VALUE - MUST NOT exist
```

| slot | missing means | why |
|---|---|---|
| `patch:` **key** | **the mod is broken** | it is the file the mod itself ships and patches *from* |
| `patch:` **value** | nothing is wrong | an optional compatibility target you do not have installed |
| `link:` **value** | nothing is wrong | ArchiveXL **synthesises** this path; it is not supposed to be a file |

## Why the values are absent on purpose

**A `patch:` value list is a compatibility menu.** A texture mod for Judy lists
every body replacer it supports - vanilla, the CET body tweaks at two versions,
HYST, burgundeltraut - and patches whichever ones are actually present. Six of
those paths being absent is the normal state of a correctly working install, and
**ArchiveXL does not log them at all**. It only complains about the key.

**A `link:` value is an alias being created.** The key is the real resource; each
value is a second name ArchiveXL makes resolve to it. A `link:` value naming a
file nobody ships is not a dangling reference - it is the feature.

## What this does to a naive scan

Measured on a 383-`.xl`, 706-archive install, 2026-09-17, by a tool that started
without this distinction and acquired it the hard way:

| rule used | reported |
|---|---|
| every path found by regex | **617 dangling** |
| keys and values, but skipping `link:` values | 16 |
| **keys only, both blocks** | **3** |

The 617 included **519 from one mod that is working perfectly** - every one a
`link:` alias. The 3 that survive are exactly the three ArchiveXL itself reports
in its log.

That last line is the point of the exercise. The static scan reproduces the
engine's own verdict **without the game having been run**, which matters because
ArchiveXL only reports what it reached: on this install one log session streamed
622 sectors and the next streamed none, so "no errors in the log" can simply mean
"nothing was visited".

## The diagnosis this actually supports

A missing `patch:` key is almost never a typo. It is a **dependency that is not
installed**, and the symptom is silence: the mod appears installed, most of it
works, and one part does nothing. On the install above, a Clouds nude patch names
three entities belonging to a mod that was never present, so three of its nine
patches are dead and four dolls keep vanilla appearance. Nothing in the mod
manager suggests anything is wrong.

And before treating one as something to fix, remember the inverse of the
[UV HQ Arms regression](/conflicts/an-archive-that-contributes-nothing): **an
inert declaration is harmless because it is inert.** Installing the missing
dependency wakes it up, and a woken patch then competes with everything else
touching that resource. Check what it would collide with first.

## Related

- [Resource patching runs on the new-game path only](/engine/archivexl-resource-patching) - when these declarations execute at all
- [There are four load orders, and only one of them is in modlist.txt](/conflicts/four-load-orders-not-one) - `.xl` ordering is filename-based and ignores modlist
