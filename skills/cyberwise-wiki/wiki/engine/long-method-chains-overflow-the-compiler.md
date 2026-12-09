---
type: Engine Mechanic
title: A long method chain stack-overflows redscript, and the crash hides every real error
description: redscript 0.5.32 (the build for patch 2.5) recurses once per link of a fluent call chain; ~130 chained .AddTarget() calls exhaust its stack, scc dies with 0xC00000FD and no error text, and the whole load order fails to compile. Also - scc only compiles a target folder literally named "scripts", which decides whether a test harness reproduces this at all.
tags: [redscript, scc, compile, crash, stack-overflow, codeware, callbacks, patch-2.5]
status: stable
generated: { by: "claude", at: "2026-11-12T03:30:00-05:00" }
---

# A long method chain stack-overflows redscript

**Measured 2026-11-12 on patch 2.5, redscript 0.5.32.** The compile of a large
load order died with exit code `-1073741571` (`0xC00000FD`, stack overflow),
printing `thread 'main' has overflowed its stack` and **no diagnostics at all**.
The redscript log stops right after the file list.

## The trigger

A fluent call chain long enough to nest the expression tree deeply:

```swift
GameInstance.GetCallbackSystem()
    .RegisterCallback(n"Entity/Attached", this, n"OnNPCSpawned")
    .AddTarget(EntityTarget.Template(r"...a.ent"))
    .AddTarget(EntityTarget.Template(r"...b.ent"))
    // ... 127 more
```

Two mods by one author did this on the measured install: **LessSamurai**
(Nexus 16129, 128 links) and **DynamicNPCItems** (16158, 136 links). Both had
compiled under the 2.31-era compiler. A 17-link chain elsewhere was fine; the
threshold is somewhere above that and below ~128.

**Large array literals are not the trigger** - a 104-element `ResRef` array in
the same file was ruled out by truncating it and still crashing.

## The fix shape

Hold the handle in a local and make each link its own statement. Identical
behaviour, flat tree:

```swift
let h = GameInstance.GetCallbackSystem().RegisterCallback(n"Entity/Attached", this, n"OnNPCSpawned");
h.AddTarget(EntityTarget.Template(r"...a.ent"));
h.AddTarget(EntityTarget.Template(r"...b.ent"));
```

Both mods declare their classes inside a `module`, so this ships as a
**whole-file override**, not an annotation (see
[[/engine/annotation-targets-resolve-globally]]).

## Why it cost an hour: the crash masks the real errors

A stack overflow ends the compile before any error is reported, so it hides
every *ordinary* failure behind it. On the measured install, fixing the two
chains revealed 55 real errors underneath - seven mods missing a new framework
dependency, one 2.5 signature change, one mod broken by a framework rewrite.
**After fixing a crash, compile again before declaring anything.**

To find a crash trigger, scan for the construct rather than bisecting mods.
Counting consecutive lines that begin `.name(` per file found both culprits in
seconds; bisecting mod folders took many compiles and was misled (next section).

## The harness trap: scc only compiles a folder named `scripts`

`scc -compile <dir>` compiles the *contents* of `<dir>` **only when the folder is
literally named `scripts`**. Point it at a mirror called `s` and it silently
compiles just the `-compilePathsFile` roots - the log lists ~20 files instead of
~1,500, exits 1 on missing-reference noise, and never reaches the crash. A
bisect whose control runs used a differently-named folder will "clear" the
guilty mod. Name the mirror `scripts`, and check the compiled-file count in the
log before trusting any verdict.

Also: on failure scc can raise a **modal dialog** and wait, so an unattended
compile appears to hang forever. Run it with a timeout and kill it.

Related: [[/engine/compile-testing-redscript]], [[/engine/reading-a-redscript-failure]].
