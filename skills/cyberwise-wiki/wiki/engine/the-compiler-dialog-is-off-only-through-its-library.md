---
type: Engine Mechanic
title: The redscript compiler's error dialog can be switched off only through its library
description: scc.exe raises a modal dialog when a compile fails and has no command-line switch to suppress it, so an unattended compile test hangs on exactly the result it exists to find. scc_lib.dll, shipped beside it, exports a C API whose settings include disable_error_popup. Also - scc writes its log beside the folder it compiles, which is how a test destroys the record of the last launch.
tags: [redscript, scc, compile, dialog, automation, c-api, scc_lib, logs]
status: stable
generated: { by: "claude", at: "2026-12-08T23:30:00-05:00" }
---

# The compiler's error dialog is off only through its library

**Measured 2026-12-08, redscript 0.5.3x on patch 2.51.**

`engine\tools\scc.exe` is the same compiler the game's launch uses, which is what
makes [compiling without launching](/engine/compile-testing-redscript) worth
doing. But when a compile **fails** it raises a modal Windows dialog and waits.
There is no switch for it. Under an agent, a scheduled task or any harness with
nobody at the screen, a failing compile does not fail - it hangs until killed,
and the one result the test exists to produce never arrives.

Killing it is not clean either. A plain `Process.Kill()` on the scc process left
its output file open by the dialog's host, and the harness then threw reading
it. Kill the process **tree** (`taskkill /T /F`) and wait for exit; open logs
with `FileShare.ReadWrite`.

## The library has the switch

`scc_lib.dll` ships in the same folder and exports a small C API (its header is
`scc.h` in the redscript repository). Since redscript 0.5.28 the settings object
has `scc_settings_disable_error_popup`. The sequence:

```
scc_settings_new(r6_dir)
scc_settings_set_custom_cache_file(s, base_bundle)
scc_settings_set_output_cache_file(s, output)
scc_settings_add_script_path(s, plugin_root)      // once per root
scc_settings_disable_error_popup(s)
r = scc_compile(s)
scc_get_success(r) / scc_copy_error(r, buf, len) / scc_free_result(r)
```

All cdecl; strings are UTF-8 `char*`. Load it in a **child process**: a native
crash inside the compiler - and it [does crash](/engine/long-method-chains-overflow-the-compiler) -
otherwise takes the caller down with it. With the dialog off, a failing compile
on the measured install returned in under a second with its error text.

Fall back to `scc.exe` under a timeout when the export is missing (older
redscript) - and say that the fallback was used, because its failures look like
timeouts.

## Where its log goes

scc writes `redscript_rCURRENT.log` into `<root>\r6\logs`, where `<root>` is
**the parent of the folder it compiles** - not the game directory it was given.
Compile the real `r6\scripts` and the test rotates the real logs, displacing the
record of [the run the game actually made](/engine/redscript-log-names-the-wrong-run).
Compile a mirror instead. The mirror's folder must be named `scripts`; scc
[compiles nothing else](/engine/long-method-chains-overflow-the-compiler).

## Related

- [Compile-testing redscript without inventing the errors yourself](/engine/compile-testing-redscript)
- [Reading a redscript failure without trusting its own explanation](/engine/reading-a-redscript-failure)
