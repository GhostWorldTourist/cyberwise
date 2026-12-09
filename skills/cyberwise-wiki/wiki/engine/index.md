# Engine and runtime

How the game and its script layers actually behave, independent of any mod. Mods
appear here only as examples.

- [A .reds file on disk is not code the game is running](/engine/compiled-script-bundle) - the compiled bundle, what is in it, and the three false absences
- [Compile-testing redscript without inventing the errors yourself](/engine/compile-testing-redscript) - three ways to manufacture thousands of errors, including the one that skips a root in total silence, and how to tell a test that ran from one that did not
- [The redscript compiler's error dialog can be switched off only through its library](/engine/the-compiler-dialog-is-off-only-through-its-library) - scc.exe hangs unattended on a failure; scc_lib's C API has the switch, and scc logs beside the folder it compiles
- [A failed launch compile writes no output line](/engine/a-failed-launch-compile-writes-no-output-line) - a check keyed on "saved to" skips every failed launch and reports the last good one as current
- [A game patch breaks RED4ext first](/engine/a-game-patch-breaks-red4ext-before-anything-else) - every plugin dies with it and the compile fails with UNRESOLVED everywhere; an offline compile shows the scripts were fine
- [An annotation target is resolved in the global scope only](/engine/annotation-targets-resolve-globally) - a module-scoped class can be named as a type but never annotated, so patching it costs a whole-file override
- [Reading a redscript failure without trusting its own explanation](/engine/reading-a-redscript-failure) - the popup's appended guess is a heuristic, and it names mods the compiler never saw
- [An archived redscript log is named for the run that replaced it](/engine/redscript-log-names-the-wrong-run) - the rotation trap, and how a compile test destroys the record of the last launch
- [Reading live game objects from CET Lua without losing the row that mattered](/engine/cet-lua-runtime) - LuaJIT limits, per-field `pcall`, and the out-param return slot that moves between builds
- [A CET mod folder without init.lua is not a mod, and a new one is not loaded until the game restarts](/engine/cet-mod-loading) - the husk left by an uninstall, whose settings a report will quote as live
- [Resource patching runs on the new-game path only, and a framework rollback can switch it off in silence](/engine/archivexl-resource-patching) - thousands of operations on a new character and zero on a save load, which makes a save load a free control experiment
- [There are two load-order systems, and a conflict scan only sees one of them](/engine/two-load-order-domains) - loose archives and REDmod are ordered by different lists, and nothing ranks across them
- [The game's own option registry outranks any mod's account of an engine setting](/engine/option-registry-is-the-authority) - what `UserSettings.json` settles that no mod file can
- [What a vendor will buy is decided by tag filters, and one record can be every vendor of a kind](/engine/vendor-buy-filters-and-shared-records) - the four tag arrays, and why one edit is inert on one record and city-wide on the next
- [Looted gear arriving broken is two TweakDB flats, and the words on screen may belong to a different mod](/engine/looted-items-can-arrive-broken) - the chance, the relabelling, and a settings toggle inert because of its own code
- [An access point answers "who is on this network" with two different functions](/engine/network-membership-has-two-functions) - GetPuppets does not route through GetImmediateSlaves, so a device-graph wrap is invisible to every NPC path, and vanilla's failed-breach response is a distraction stim
- [In an .xl, position decides whether a path must exist](/engine/position-decides-whether-an-xl-path-must-exist) - a patch key must exist, a patch value is an optional target, a link value must NOT exist; ignoring the difference turns 3 faults into 617
- [A long method chain stack-overflows redscript, and the crash hides every real error](/engine/long-method-chains-overflow-the-compiler) - ~130 chained `.AddTarget()` calls kill scc 0.5.32 with 0xC00000FD and no text, masking every real error; and scc only compiles a folder named `scripts`
- [Persistent-state hooks run on the job pool](/engine/persistent-state-hooks-run-on-job-threads) - GameAttached, GetAccessPoints and friends fire on up to 16 job threads at once on 2.5; pushing to a shared script array from them corrupts the heap, so queue a ScriptableSystemRequest like vanilla does
