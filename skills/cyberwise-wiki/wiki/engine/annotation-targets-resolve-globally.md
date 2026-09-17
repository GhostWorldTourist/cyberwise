---
type: Engine Mechanic
title: An annotation target is resolved in the global scope only
description: A class declared inside a mod's module can be named as a type from another file, but it cannot be named as an annotation target - not by importing the module, and not by declaring the same module. The same identifier resolves in one position and fails in the other, which makes the error read as a typo.
tags: [redscript, annotations, modules, patching, overrides]
status: stable
generated: { by: "claude", at: "2026-09-16T22:45:00-04:00" }
---

# An annotation target is resolved in the global scope only

`@wrapMethod`, `@replaceMethod`, `@addMethod` and `@addField` take a class name.
**That name is looked up in the global scope, and nowhere else.** Module
membership does not apply to it, and neither does `import`.

This matters the moment you try to patch another *mod* rather than the base
game. Base-game classes are global, so annotating them always works and the
limitation never shows. A mod that opens its file with `module Something` puts
its classes out of reach of annotations permanently - and the failure is
`UNRESOLVED_REF` on a name that is demonstrably in scope two lines away.

## The behaviour, as a control matrix

Measured against a real mod's module-scoped class on 2026-09-16, patch 2.31,
each probe a single file compiled against the live load order:

| probe | file says | the class is used as | result |
|---|---|---|---|
| A | `module TheirModule` | a **type** (`ref<TheirClass>`) | compiles |
| B | `import TheirModule.*` | a **type** | compiles |
| C | `import TheirModule.*` | an **annotation target** | `UNRESOLVED_REF` |
| D | *(nothing)* | a **global** class as an annotation target | compiles |

A and B are the ones that make this confusing. **The class resolves perfectly
well as a type** by either route, so the name is unambiguously visible to the
compiler in that file. Move the identical name into the annotation's parentheses
and it stops resolving. D confirms the annotation itself is fine.

So the error message - `unresolved reference 'TheirClass'` - is true about the
scope the annotation searched and misleading about everything else. It reads as
"you typed the name wrong" when the name is correct and reachable.

## What this rules out, and what is left

There is **no annotation-based route** to a method on a module-scoped class in
another mod. Declaring the same module does not work either; that was the
obvious next guess and it fails identically to the import.

That leaves the whole-file override: ship the author's file with your change in
it, and win the load-order conflict. It is the heavier option and carries the
usual cost - it **keeps winning over the author's own fixes** until somebody
re-derives it against each update, so it needs recording where the next person
will see it. But when the target is module-scoped it is not the heavier of two
options, it is the only one.

The practical consequence when choosing what to patch: **check for a `module`
line at the top of the file before planning the patch**, not after writing it. A
mod with no `module` line can be patched with a small composable annotation; a
mod with one costs a whole-file override and an ongoing maintenance obligation.
That is often enough to change which of two candidate fixes is worth doing.

## Establish this with a harness you have reason to trust

The finding above was originally derived, asserted, and **parked as unproven**,
because the compile harness that produced it was itself broken at the time - it
was silently dropping a framework root and manufacturing unrelated
`UNRESOLVED_REF` errors on a pristine tree
([compile-testing redscript](/engine/compile-testing-redscript)). Two failures
that produce the same error code are very easy to merge into one wrong
conclusion.

What separated them was a **clean baseline**. Once an untouched tree compiled
with zero errors, a candidate that produced exactly two errors, both inside its
own file, was evidence about the candidate and nothing else. Before that, the
same two errors were indistinguishable from harness noise.

> A compile failure is only evidence about your change if you have watched the
> same harness pass on the tree without it.

## Related

- [Compile-testing redscript without inventing the errors yourself](/engine/compile-testing-redscript) - getting to a trustworthy baseline first
- [Reading a redscript failure without trusting its own explanation](/engine/reading-a-redscript-failure) - censusing errors rather than taking the summary
