---
type: Engine Mechanic
title: Persistent-state hooks run on the job pool - never mutate a shared script array from one
description: On patch 2.5, methods on device and puppet persistent-state classes (GameAttached, GetAccessPoints, HasNetworkBackdoor, GetAllChoices, FinalizeNetrunnerDive...) are called from many job threads at once. A redscript array shared between those calls - a registry on a ScriptableSystem, say - gets pushed to concurrently, which can reallocate it twice and corrupt the heap. Queue a ScriptableSystemRequest instead, as vanilla does.
tags: [redscript, threading, job-threads, heap-corruption, crash, ScriptableSystem, QueueRequest, persistent-state, patch-2.5]
status: stable
generated: { by: "claude", at: "2026-12-07T15:20:00-05:00" }
---

# Persistent-state hooks run on the job pool

**Measured 2026-12-07 on patch 2.5.** A mod's debug lines, written through
`LogChannel`, carry the calling thread's id in CET's `scripting.log`
(`[date] [tid] text`). The game's main thread is named `GameThread` in a
debugger's thread list, which gives its id.

Grouping one mod's lines by thread over a 30-minute session gave:

| hook (class) | distinct threads |
|---|---|
| `AccessPointControllerPS.GameAttached` | 15 |
| `SharedGameplayPS.GetAccessPoints` | 16 |
| `AccessPointControllerPS.FinalizeNetrunnerDive` | 3 |
| `MasterControllerPS.GetPuppets` | 9 |

Several of these fired **in the same second on different threads**. So these
methods are not "game logic on the main thread". They are called from the job
pool, concurrently.

## Why it matters

Redscript arrays are not thread-safe. `ArrayPush` can reallocate: two threads
pushing into the **same** array at once can both reallocate it, and then free
the same block. That is heap corruption. It does not crash at the push. It
crashes later, somewhere unrelated, in the engine's allocator. A crash stack
full of allocator frames and nothing from the mod is exactly what it leaves
behind.

The trap is a registry on a `ScriptableSystem` (one instance, shared by every
caller) that is filled from a persistent-state hook. "Register each device as
it attaches" looks harmless and is exactly this bug.

The dedupe in such a registry fails too. The mod measured above logged
"registered, registry=54" from three threads at once. Its "first time only"
check was being raced.

## What to do instead

Use the pattern vanilla device code already uses to reach `NetworkSystem`:

1. **Mutate shared lists only in request handlers.** From the hook, build a
   `ScriptableSystemRequest` subclass and call `system.QueueRequest(r)`. The
   system handles it in `private func On<RequestClass>(request: ref<RequestClass>)`.
   This matches on the class's short name, even in a module.
   `scriptableDeviceBasePS.script` queues `RegisterNetworkLinkRequest` this
   way, and `NetworkSystem` changes its arrays only in the handlers.
2. **If hooks must read a list,** give them an immutable copy built in a
   handler and swapped in. Double-buffer it, and don't republish faster than
   a reader could still be holding the previous copy.
3. **Keep per-object facts on the object as scalars.** An `@addField` Bool or
   Int on the persistent-state class needs no allocation, so a race on one costs
   at most a duplicate log line.

**Verify, don't assume, that handlers run serially.** Tag the handler's log
lines and check that they all share one thread id.

Scalars on the shared system (a Bool, a Float timestamp) are not a heap hazard.
A race there is a logic race, not memory corruption.
