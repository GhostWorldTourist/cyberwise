---
name: cyberwise-modbase
description: Build and maintain a per-user knowledge base covering every mod actually deployed on this install - the inventory that comes from the deployment manifest rather than a manager's list, how to derive a Nexus id without guessing one, and the order to document them in. Use when asked what a mod does, when auditing a large load order, or when starting a documentation pass.
---

# Cyberwise: the mod base

> **Verified:** Cyberpunk 2077 patch 2.31 - August 2026

Load `cyberwise` for the method rules and `cyberwise-wiki` for the article
format. Everything this skill produces goes in the **user** bundle and **never
ships** - see the boundary in `cyberwise-wiki`.

## Start from what is deployed, never from a list

```powershell
tools\Get-ModInventory.ps1 -GameRoot '<path>' -OutFile inventory.json
```

This reads `<GameRoot>\vortex.deployment.json`, which stamps every deployed file
with the staging mod that put it there. That matters for two reasons:

- **Staged is not deployed.** A manager's list holds disabled mods on purpose,
  and naming one in a report discredits every other name in it.
- **Nothing on disk says who owns a file.** `archive\pc\mod` is a flat pile of
  archives. The manifest is the only mapping back to an owner, and without it
  "which mod put this here" is unanswerable.

On the reference install this yields **812 deployed mods from 8,699 files**.

**On MO2 there is no manifest - the profile is the record.** Pass `-Mo2` (and
`-Mo2Instance` / `-Mo2Profile` when it is not the default) to read the enabled
mods in `modlist.txt`, layered by priority, with each id taken from the mod's own
`meta.ini`. An MO2 folder name is user-edited, so **no id is ever derived from
one**; a mod with no `meta.ini` id reports none. `Get-ModDependencies.ps1`,
`New-ModStubs.ps1` and `Get-NexusModStatus.ps1` take the same switches.

## Nexus ids are DERIVED, and a derived id can be wrong

Vortex names staging folders after the download, in one of two shapes:

```
Immersive Bullet Holes-15309-2k-1718581479        Name-<id>-<version>-<unix stamp>
0-Engine Pure CET 27967 0.18.6 2026-06-29T14-25Z  Name <id> <version> <ISO date>
```

The inventory reports the id **with the pattern that produced it**, so a reader
can judge the claim. 801 of 812 resolve; the other 11 have no id at all, because
a mod installed from a local zip or built by hand never had one.

**Verify a sample against the API before building anything on top of the ids.**
An id derived wrong does not fail - it silently points every later lookup at a
different author's mod page, and the article that results is confidently about
the wrong software. The API key lives in Proton Pass and the agent session
expires; when it does, this whole avenue is blocked and the local sources below
are the fallback, not a lesser option.

## Is the installed file still the current one?

```powershell
tools\Get-NexusModStatus.ps1 -Mo2 -Requirements -SaveJson nexus.json
tools\Get-NexusModStatus.ps1 -Mo2 -FromJson nexus.json     # re-judge offline
```

"The latest version" is three lookups on Nexus, and each shortcut installed the
wrong file on a real rebuild. A mod's headline `version` is not a file. The
`file_updates` chain links an old file to its replacement - but authors re-link
by hand, and **a link can point backwards**: Weapon Conditioning's current MAIN
1.4.4 linked to the older 1.4.2, so a blind walk "updated" it to 1.4.3. The tool
follows a link only forward in upload time. And an author can archive a file
and upload a new MAIN with **no link at all** (Load Begone 2.1.1a, ARCHIVED,
current 3.4.0), which only a comparison against the current MAIN files catches.

`-Requirements` lists what each mod page declares it needs with nothing
installed to satisfy it. Those lists are author-written and some entries are
optional; it is a reading list, not an install list.

## The local sources outrank the mod page

A description is what the author says it does. These are what it does:

| question | read |
|---|---|
| what settings exist, and their defaults | `r6\scripts\<mod>\Config.reds`, `@runtimeProperty("ModSettings.*")` |
| what the user actually set | `red4ext\plugins\mod_settings\user.ini` |
| what records it adds or changes | `r6\tweaks\**\*.yaml` |
| what it hooks | `@wrapMethod` / `@replaceMethod` / `@addField` in its `.reds` |
| what it registers | `registerHotkey` / `registerForEvent` in its CET `init.lua` |
| what files it contests | `cyberwise-conflicts` |

A settings table built from `Config.reds` defaults plus `user.ini` overrides is
checkable and dated. One built from a mod page is a paraphrase of marketing.

## Who needs whom - measure it, do not rank it by reputation

"Frameworks first" below is only useful if you know which mods actually ARE
frameworks on THIS install. Reputation is a bad proxy: a mod everyone calls a
library may have no deployed consumers here, and a mod nobody thinks of that way
may carry twenty.

```powershell
tools\Get-ModDependencies.ps1                  # summary, most-depended-on, orphan candidates
tools\Get-ModDependencies.ps1 -Mod 'Codeware'  # both directions for one mod
tools\Get-ModDependencies.ps1 -Json            # the graph, for a report
```

It builds the graph from `vortex.deployment.json` (or, with `-Mo2`, the profile's
enabled mods), so it describes what is deployed rather than what is staged - see
the deployment-manifest rule above.

**Hard and soft are not degrees of the same thing.** A hard edge is
`import Some.Module`: remove the provider and the WHOLE redscript compile fails,
taking every unrelated mod down with it. A soft edge - `@if(ModuleExists(...))`,
CET's `GetMod(...)` - is a mod being polite, and breaks only itself. When someone
asks "can I remove this", the answer is a different sentence for each.

**An orphan candidate is a question, not a verdict.** The list means: it provides
modules, nothing deployed imports them, and it does nothing on its own. All three
have to hold, and the tool still prints the three ways it can be wrong. Read them.

**Two bugs this has already had, both of which made it lie quietly:**

- **`import Foo.Bar.*` was capturing `Foo.Bar.`**, trailing dot included, which
  matches no declared module. 943 of 1637 imports on the reference install are
  that shape, so the graph showed **5 hard edges instead of 97** - and listed
  RedFileSystem as an orphan when three mods import it. A dependency tool that
  under-reports is worse than none: its output is read as permission to delete.
  Fixed 2026-09-09.
- **A mod can act on its own with no annotation at all.** A class extending
  `ScriptableService`/`ScriptableSystem` registers itself and runs `cb func On...`
  callbacks with nothing to grep for. Missing that filled the orphan list with
  mods that were working fine.

Both were caught by disbelieving a suspiciously clean number. Do that.

## Order to document in

Depth is not free, so spend it where it is repaid:

1. **Frameworks** - anything other mods depend on. Wrong here poisons
   everything. `Get-ModDependencies.ps1` names them in dependent order, so this
   step is a reading rather than a guess.
2. **Settings-bearing mods** - a `Config.reds` or a Mod Settings category means
   there are decisions to record, and decisions are what a user comes back for.
3. **Mods already implicated in a finding** - the investigation is already done.
4. **Mods that hook shared systems** - loot, inventory, vendors, status effects,
   save/load. These are where interactions come from.
5. **Everything else** - name, layer, files, id. A stub that says where a mod
   lives is worth having; a stub that guesses what it does is not.

Track coverage in the bundle's own `log.md` and an `index.md` per directory.
**Never let the index claim an article that is a stub** - a listing that
overstates coverage is how a documentation pass quietly stops being trusted.

## Tools

| tool | what it does |
|---|---|
| `tools/Get-ModInventory.ps1` | every deployed mod, its layers, its files, and its derived Nexus id with the pattern that produced it |
| `tools/New-ModStubs.ps1` | one OKF article per deployed mod in the USER bundle, recording only what is true from disk |
| `tools/Get-ModDependencies.ps1` | who needs whom across the deployed load order, hard vs soft, and which mods are carrying nobody |
| `tools/Get-NexusModStatus.ps1` | which installed files Nexus has superseded, and declared requirements with nothing installed |
