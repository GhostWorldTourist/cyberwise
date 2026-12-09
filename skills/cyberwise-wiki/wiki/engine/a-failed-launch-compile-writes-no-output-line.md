---
type: Engine Mechanic
title: A failed launch compile writes no output line, so "the last successful compile" is not "the last compile"
description: redscript's log records where it saved the compiled bundle only when the compile succeeds. A check that identifies launch compiles by that line silently skips every failed launch and reports the last good one as current - green, after a launch that compiled nothing. Identify a launch by the folder it compiled instead.
tags: [redscript, logs, compile, readiness, false-negative]
status: stable
generated: { by: "claude", at: "2026-12-08T23:30:00-05:00" }
---

# A failed launch compile writes no output line

**Found 2026-12-08**, when a readiness check said READY an hour after the game
had failed to compile every script on launch.

A redscript log from a launch carries, among others:

```
Compiling files in C:\...\Cyberpunk 2077\r6\scripts:
...
Output successfully saved to C:\...\r6\cache\final.redscripts.modded
```

**The second line exists only when the compile succeeded.** A check that tells a
launch log from a test-compile log by looking for "saved to `<game>\r6\cache`"
never sees a failed launch at all. It walks back to the newest log that has the
line - the last *good* launch - and reports that as the current state. The
failure that prompted the check is exactly the one it cannot see.

Identify a launch by **what it compiled** instead: the `Compiling files in` path
is written before anything can fail. A log whose compile folder is the install's
own `r6\scripts` is a launch; one whose folder is anywhere else is a test.
Use the output line only to confirm success, never to decide which run a log
belongs to.

On MO2 both paths are recorded against the real game root while the log itself
lands in `overwrite\` - map them onto whatever folder is being checked
([an MO2 profile can be read without MO2](/install/an-mo2-profile-can-be-read-without-mo2)).

## Related

- [An archived redscript log is named for the run that replaced it](/engine/redscript-log-names-the-wrong-run)
- [A .reds file on disk is not code the game is running](/engine/compiled-script-bundle)
