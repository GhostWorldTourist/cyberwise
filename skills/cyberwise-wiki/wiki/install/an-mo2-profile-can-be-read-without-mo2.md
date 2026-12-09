---
type: Environment
title: An MO2 profile can be read without MO2, and laid out as the folder the game would see
description: The "run it through the manager" advice is only half true. An MO2 profile is plain files - ModOrganizer.ini, modlist.txt, one folder and one meta.ini per mod - and the game's view of it, the generated archive load order included, can be reproduced exactly from them. Four rules decide whether the reproduction is right, and each one produced a wrong answer before it was written down.
tags: [mo2, mod-organizer, load-order, archive, modlist, meta-ini, overwrite, vfs]
status: stable
generated: { by: "claude", at: "2026-12-08T23:30:00-05:00" }
---

# An MO2 profile can be read without MO2

**Measured 2026-12-08** on MO2 2.5.2 with the Cyberpunk game plugin 3.0.0, a
263-mod profile. Reproduced from the profile alone: all 256 positions of the
archive load order the next launch generated, 3,885 winning files, 18 shadowed.

MO2's virtual filesystem means a plain shell sees no mods, and
[the usual advice](/install/how-the-install-is-assembled) is to inspect through
MO2. That works, but it makes every check depend on a GUI. The profile itself is
ordinary files, and nothing about the game's view of it is hidden:

| file | holds |
|---|---|
| `ModOrganizer.ini` (instance) | game path, `base_directory`, selected profile, plugin settings |
| `profiles\<p>\modlist.txt` | which mods are enabled, and their priority |
| `mods\<mod>\` | that mod's files, laid out as the game root |
| `mods\<mod>\meta.ini` | the Nexus mod id, the installed **file** id, the version |
| `overwrite\` | everything a launch wrote - logs, generated configs |

A global instance's ini lives under `%LOCALAPPDATA%\ModOrganizer\<name>\`; a
portable one beside `ModOrganizer.exe`. It is QSettings-encoded:
`@ByteArray(...)` wrappers, doubled backslashes, URL-encoded plugin keys.

## The four rules

**1. `modlist.txt`: top line = highest priority.** The left pane shows the list
the other way up, so "lower in the list" means opposite things in the file and on
screen. Phrase priority as *wins over*, never as *above*. `overwrite\` sits above
every mod. Only lines starting `+` (enabled), `-` (disabled) or `*` (unmanaged)
are entries; a `<name>_separator` is a separator.

**2. The archive load order is generated at launch, not stored.** The Cyberpunk
plugin writes `archive\pc\mod\modlist.txt` each launch from the active mods:

- only `archive\pc\mod\*.archive` at exactly that depth - an archive in a
  subfolder is not listed;
- mods walked **bottom-up** (lowest priority first), so the highest-priority
  mod's archives land last - **unless the plugin's `reverse_archive_load_order`
  is set**, when it walks top-down. Read the flag; do not assume either;
- within one mod, archives in **raw directory order** - NTFS ordinal, not a
  culture sort. `Sort-Object` put `raid_zippedsuit` before `raid_zipped_bot`
  where MO2 does not, and the reproduction was wrong at exactly those positions;
- fewer than two qualifying archives and **no list is written at all**.

**3. `1\fileid=` in `meta.ini` is how MO2 knows which Nexus file is installed.**
A tool that writes it from an escaping string turns `\f` into a form feed. MO2
then reads no file id, and its update check for that mod stops - silently, for
every mod written that way. On the measured install a hand-rolled installer had
done it to 127 mods before anything noticed. A control character in `meta.ini`
is always this bug.

**4. MO2 rewrites `modlist.txt` and `meta.ini` when it exits.** An edit made
while it is running is reverted without a message. Check `ModOrganizer.exe` is
not running before writing either.

## Laying it out

Layer the enabled mods from lowest priority to highest, then `overwrite\`; the
last writer of each relative path wins. That is the game's view of every file. Add
the archive `modlist.txt` rule 2 generates, and the folder can be handed to any
tool that reads a game root - conflict scans, the readiness check, a compile test.

Copy everything except archives; **hardlink** archives, which run to gigabytes and
are never edited. A hardlink only works on the same volume as MO2's `mods\`, and
symlinks need elevation on Windows, so on a cross-volume layout the archives are
either copied or left out - say which.

Record which mod supplied each file beside the layout. Without that, a finding
against the folder names a file, not a mod anybody can act on.

## Logs land in overwrite, with game-root paths in them

A launch through MO2 writes its logs into `overwrite\`, and those logs record
paths under the **real** game root - where the files are not. Anything that reads
a logged path and opens it has to map it onto the layout first, or it reports
the file missing.

## Related

- [What the game directory shows you depends on how the mods got there](/install/how-the-install-is-assembled)
- [The deployment manifest is the inventory](/install/the-deployment-manifest) - the Vortex equivalent
- [Compile-testing redscript](/engine/compile-testing-redscript) - which needs a laid-out folder on MO2
