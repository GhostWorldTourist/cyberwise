# Invoke-ScriptCompile.ps1 -- compile an install's redscript offline, without touching it.
#
#     .\Invoke-ScriptCompile.ps1 -GameRoot '<path>'             # Vortex / manual install
#     .\Invoke-ScriptCompile.ps1 -GameRoot 'D:\cw-view'         # an Expand-Mo2View folder
#     .\Invoke-ScriptCompile.ps1 -GameRoot '<path>' -Json
#
# ---------------------------------------------------------------------------
# WHY THIS EXISTS
# ---------------------------------------------------------------------------
#
# A launch is the slow, destructive way to learn a load order does not compile:
# the game has to start, the failure is a dialog, and the log that records it
# overwrites the one from the last good launch. scc.exe - the compiler redscript
# ships - can do the same compile in seconds from a shell, and the family has
# documented the recipe for months. Every hand-run of it then re-learned the
# same four traps, so this runs it once, correctly:
#
#   1. scc WRITES ITS LOG NEXT TO WHAT IT COMPILES - into <root>\r6\logs,
#      rotating at five files. Pointed at a real install it destroys the
#      redscript log history and replaces the record of the last real launch
#      with a test. Measured against an MO2 view on 2026-12-08: the view's
#      rCURRENT was rotated out by the probe. So the scripts are MIRRORED into a
#      sandbox and compiled there; nothing under -GameRoot is ever written.
#
#   2. THE MIRROR MUST BE NAMED `scripts`. scc compiles the contents of -compile
#      only when the folder is literally called that; otherwise it compiles the
#      plugin roots alone, ~20 files, and reports noise as a verdict.
#
#   3. PLUGIN SCRIPT ROOTS GO IN THE PATHS FILE, r6\scripts DOES NOT. Every
#      red4ext\plugins\<x> folder holding .reds is listed (Codeware, TweakXL,
#      ArchiveXL...); omit them and every mod using them "fails"; list
#      r6\scripts there too and everything is defined twice.
#
#   4. scc.exe RAISES A MODAL DIALOG ON FAILURE AND WAITS FOREVER - on the
#      user's desktop, for a compile they did not start. The CLI has no switch
#      for it. The LIBRARY does: scc_lib.dll exports
#      scc_settings_disable_error_popup (redscript 0.5.28+), which is how
#      RED4ext compiles at launch. So the compile goes through the library's C
#      API (scc.h), in a CHILD process - a compiler crash, such as the stack
#      overflow below, then kills the child and not the shell. Only when the
#      library is too old to have the switch, or -Scc names a stand-in, does it
#      fall back to scc.exe, under a timeout, killing the whole process tree.
#
# A stack overflow (exit 0xC00000FD, no error text) is called out by name: it
# ends the compile before any diagnostic, so "0 errors" from a crashed compile is
# not a pass. See /engine/long-method-chains-overflow-the-compiler.
#
# Each error is attributed to the MOD that shipped the file when that is
# knowable - from an Expand-Mo2View ledger or a Vortex deployment manifest -
# because "UNRESOLVED_REF in DVRCF_SchemaCache.reds" is not something anyone can
# find in their mod manager.

[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $GameRoot,

    # Where the sandbox goes. Default: a fresh folder under %TEMP%, removed
    # afterwards unless -Keep.
    [string] $WorkDir,
    [switch] $Keep,

    # Seconds before a hung scc (the modal dialog) is killed.
    [int] $TimeoutSeconds = 300,

    # The compiler to run. Defaults to the one the install ships, which is the
    # one the game will use. A test can point this at a stand-in.
    [string] $Scc,

    [switch] $Json
)

# --- upstream guard ---------------------------------------------------------
# Advisory, and only that: silent while this copy matches what shipped, one
# short line when it does not, and it never blocks or changes an exit code.
# Rationale, and why it is deliberately not a PreToolUse hook: UpstreamGuard.ps1.
$cwGuard = Join-Path $PSScriptRoot 'UpstreamGuard.ps1'
if (Test-Path -LiteralPath $cwGuard) { try { . $cwGuard; Invoke-CwStartupGuard } catch { } }


$ErrorActionPreference = 'Stop'

$GameRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($GameRoot)
$scripts  = Join-Path $GameRoot 'r6\scripts'
if (-not (Test-Path -LiteralPath $scripts)) { throw "no r6\scripts under '$GameRoot' - nothing to compile" }

if (-not $Scc) { $Scc = Join-Path $GameRoot 'engine\tools\scc.exe' }
if (-not (Test-Path -LiteralPath $Scc)) {
    throw "no compiler at '$Scc'. redscript ships engine\tools\scc.exe; is redscript installed (and, under MO2, is this an Expand-Mo2View folder)?"
}

# The VANILLA bundle scc compiles against. Older redscript overwrote
# final.redscripts in place and kept the original as .bk; from patch 2.5 it
# writes to cache\modded and .bk is a plain copy. .bk first is right in both.
$base = @('r6\cache\final.redscripts.bk', 'r6\cache\final.redscripts') |
    ForEach-Object { Join-Path $GameRoot $_ } | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $base) { throw "no r6\cache\final.redscripts under '$GameRoot' - the base game's script bundle is required" }

# --- who shipped which file -----------------------------------------------------
$owners = @{}
$ownerSource = 'folder name'
$viewJson = Join-Path $GameRoot 'cyberwise.view.json'
$vortex   = Join-Path $GameRoot 'vortex.deployment.json'
if (Test-Path -LiteralPath $viewJson) {
    foreach ($f in ([IO.File]::ReadAllText($viewJson) | ConvertFrom-Json).files) { $owners[$f.relPath.ToLowerInvariant()] = $f.source }
    $ownerSource = 'MO2 view ledger'
} elseif (Test-Path -LiteralPath $vortex) {
    foreach ($f in ([IO.File]::ReadAllText($vortex) | ConvertFrom-Json).files) { $owners[($f.relPath -replace '/', '\').ToLowerInvariant()] = $f.source }
    $ownerSource = 'Vortex deployment manifest'
}

# --- sandbox ---------------------------------------------------------------------
$made = -not $WorkDir
if (-not $WorkDir) { $WorkDir = Join-Path ([IO.Path]::GetTempPath()) ('cw-compile-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
$WorkDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkDir)
$sbScripts = Join-Path $WorkDir 'r6\scripts'     # MUST be named `scripts` - trap 2
$sbCache   = Join-Path $WorkDir 'r6\cache'
New-Item -ItemType Directory -Path $sbScripts, $sbCache, (Join-Path $WorkDir 'r6\logs') -Force | Out-Null
Copy-Item -LiteralPath $base -Destination (Join-Path $sbCache 'final.redscripts') -Force

# Mirror only the sources. A mod's r6\scripts can also hold configs and docs the
# compiler never reads.
$srcLen = $scripts.TrimEnd('\').Length + 1
$mirrored = 0
foreach ($f in [IO.Directory]::EnumerateFiles($scripts, '*.reds', [IO.SearchOption]::AllDirectories)) {
    $dst = Join-Path $sbScripts $f.Substring($srcLen)
    $d = Split-Path -Parent $dst
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    [IO.File]::Copy($f, $dst, $true)
    $mirrored++
}

# Plugin script roots - trap 3. Read in place; scc does not write beside them.
$pluginRoots = @()
$plugins = Join-Path $GameRoot 'red4ext\plugins'
if (Test-Path -LiteralPath $plugins) {
    $pluginRoots = @(Get-ChildItem -LiteralPath $plugins -Directory | Where-Object {
        [IO.Directory]::EnumerateFiles($_.FullName, '*.reds', [IO.SearchOption]::AllDirectories) | Select-Object -First 1
    } | ForEach-Object FullName)
}
$pathsFile = Join-Path $WorkDir 'paths.txt'
[IO.File]::WriteAllLines($pathsFile, [string[]]$pluginRoots)

# --- compile ---------------------------------------------------------------------
$outFile = Join-Path $WorkDir 'scc.out.txt'
$errFile = Join-Path $WorkDir 'scc.err.txt'
$bundle  = Join-Path $sbCache 'out.redscripts'
$lib     = Join-Path (Split-Path -Parent $Scc) 'scc_lib.dll'
$useApi  = (-not $PSBoundParameters.ContainsKey('Scc')) -and (Test-Path -LiteralPath $lib) -and
           ([Environment]::Is64BitProcess)

# The library worker. Written into the sandbox and run in a child process, so
# the native compiler is never loaded into this one. It reports through a JSON
# file; diagnostics themselves land in <sandbox>\r6\logs, as for a launch.
$worker = @'
param([string] $Lib, [string] $R6, [string] $PathsFile, [string] $Cache, [string] $Output, [string] $Result)
$ErrorActionPreference = 'Stop'
try {
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class CwScc {
    [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr LoadLibraryW(string p);
    [DllImport("kernel32", CharSet = CharSet.Ansi)] static extern IntPtr GetProcAddress(IntPtr h, string n);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate IntPtr NewFn(byte[] s);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void SetFn(IntPtr st, byte[] s);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void FlagFn(IntPtr st);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate IntPtr PtrFn(IntPtr p);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void FreeFn(IntPtr p);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate UIntPtr CopyFn(IntPtr r, byte[] b, UIntPtr n);
    static byte[] Z(string s) { return Encoding.UTF8.GetBytes(s + "\0"); }
    static T F<T>(IntPtr h, string n) where T : class {
        IntPtr p = GetProcAddress(h, n);
        return p == IntPtr.Zero ? null : (T)(object)Marshal.GetDelegateForFunctionPointer(p, typeof(T));
    }
    // Returns null on success, the compiler's error text on failure. popup is
    // set to whether the library could switch the dialog off.
    public static string Compile(string lib, string r6, string[] paths, string cache, string output, out bool popupOff) {
        IntPtr h = LoadLibraryW(lib);
        if (h == IntPtr.Zero) throw new Exception("cannot load " + lib + " (error " + Marshal.GetLastWin32Error() + ")");
        var mk = F<NewFn>(h, "scc_settings_new");
        var setCache = F<SetFn>(h, "scc_settings_set_custom_cache_file");
        var setOut = F<SetFn>(h, "scc_settings_set_output_cache_file");
        var addPath = F<SetFn>(h, "scc_settings_add_script_path");
        var noPopup = F<FlagFn>(h, "scc_settings_disable_error_popup");
        var compile = F<PtrFn>(h, "scc_compile");
        var success = F<PtrFn>(h, "scc_get_success");
        var copyErr = F<CopyFn>(h, "scc_copy_error");
        var free = F<FreeFn>(h, "scc_free_result");
        popupOff = noPopup != null;
        if (mk == null || compile == null || free == null || success == null || copyErr == null || setCache == null || addPath == null || !popupOff)
            throw new Exception("NOAPI");
        IntPtr st = mk(Z(r6));
        setCache(st, Z(cache));
        if (setOut != null) setOut(st, Z(output));
        foreach (var p in paths) addPath(st, Z(p));
        noPopup(st);
        IntPtr res = compile(st);
        try {
            if (success(res) != IntPtr.Zero) return null;
            var buf = new byte[1 << 20];
            ulong n = copyErr(res, buf, new UIntPtr((ulong)buf.Length)).ToUInt64();
            return Encoding.UTF8.GetString(buf, 0, (int)n);
        } finally { free(res); }
    }
}
"@
$paths = @(Get-Content -LiteralPath $PathsFile | Where-Object { $_ })
$off = $false
    $err = [CwScc]::Compile($Lib, $R6, [string[]]$paths, $Cache, $Output, [ref]$off)
    $o = @{ api = $true; ok = ($null -eq $err); error = $err }
} catch {
    # Anything before the compile itself - a library too old to switch the
    # dialog off (NOAPI), a failed Add-Type - means: use the CLI instead.
    $o = @{ api = $false; ok = $false; error = $_.Exception.Message }
}
[IO.File]::WriteAllText($Result, ($o | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
'@

function Stop-Tree([int] $ProcessId) {
    # Kill() alone returns before the handles are released, and a child of scc
    # can keep the redirected output open - the first version then failed to
    # read its own log. Take the tree, then wait for it to actually be gone.
    & taskkill.exe /PID $ProcessId /T /F 2>$null | Out-Null
    try { (Get-Process -Id $ProcessId -ErrorAction Stop).WaitForExit(10000) | Out-Null } catch { }
}

function Read-Shared([string] $Path) {
    # FileShare.ReadWrite: never fail on a file something else still holds.
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try { return (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
}

$sw = [Diagnostics.Stopwatch]::StartNew()
$mode = 'cli'
$apiError = $null
$timedOut = $false
$exit = $null

if ($useApi) {
    $workerPath = Join-Path $WorkDir 'cw-scc-worker.ps1'
    $resultPath = Join-Path $WorkDir 'cw-scc-result.json'
    [IO.File]::WriteAllText($workerPath, $worker, (New-Object Text.UTF8Encoding $false))
    $host64 = (Get-Process -Id $PID).Path
    $q = { param($s) '"' + $s + '"' }
    $wargs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (& $q $workerPath),
               '-Lib', (& $q $lib), '-R6', (& $q (Join-Path $WorkDir 'r6')), '-PathsFile', (& $q $pathsFile),
               '-Cache', (& $q (Join-Path $sbCache 'final.redscripts')), '-Output', (& $q $bundle), '-Result', (& $q $resultPath))
    $p = Start-Process -FilePath $host64 -ArgumentList $wargs -RedirectStandardOutput $outFile -RedirectStandardError $errFile -PassThru -NoNewWindow
    $timedOut = -not $p.WaitForExit($TimeoutSeconds * 1000)
    if ($timedOut) { Stop-Tree $p.Id } else { $exit = $p.ExitCode }
    if (Test-Path -LiteralPath $resultPath) {
        $r = [IO.File]::ReadAllText($resultPath) | ConvertFrom-Json
        if ($r.api) { $mode = 'api'; $apiError = $r.error }
        # NOAPI: a library too old to switch the dialog off. Fall through.
    } elseif (-not $timedOut) {
        # No result file and no timeout: the compiler took the child down.
        $mode = 'api'
    }
}

if ($mode -eq 'cli') {
    $q = { param($s) '"' + $s + '"' }
    $argList = @('-compile', (& $q $sbScripts), '-compilePathsFile', (& $q $pathsFile),
                 '-customCacheDir', (& $q $sbCache), '-outputCacheFile', (& $q $bundle))
    $p = Start-Process -FilePath $Scc -ArgumentList $argList -RedirectStandardOutput $outFile -RedirectStandardError $errFile -PassThru -NoNewWindow
    $timedOut = -not $p.WaitForExit($TimeoutSeconds * 1000)
    if ($timedOut) { Stop-Tree $p.Id } else { $exit = $p.ExitCode }
}
$sw.Stop()

# Diagnostics: the run's own log first (where both routes write them), then
# whatever reached the console.
$text = (Read-Shared (Join-Path $WorkDir 'r6\logs\redscript_rCURRENT.log')) + "`n" +
        (Read-Shared $outFile) + "`n" + (Read-Shared $errFile) + "`n" + [string]$apiError

# --- read the result ------------------------------------------------------------
function Get-Owner([string] $path) {
    if (-not $path) { return $null }
    $rel = $null
    $sb = $sbScripts.TrimEnd('\') + '\'
    if ($path.StartsWith($sb, [StringComparison]::OrdinalIgnoreCase)) { $rel = 'r6\scripts\' + $path.Substring($sb.Length) }
    else {
        $gr = $GameRoot.TrimEnd('\') + '\'
        if ($path.StartsWith($gr, [StringComparison]::OrdinalIgnoreCase)) { $rel = $path.Substring($gr.Length) }
    }
    if (-not $rel) { return $null }
    $o = $owners[$rel.ToLowerInvariant()]
    if ($o) { return $o }
    # No ledger: the folder under the layer root is the best name on disk.
    $parts = $rel -split '\\'
    if ($parts.Count -ge 4 -and $parts[0] -eq 'r6') { return $parts[2] }
    if ($parts.Count -ge 4 -and $parts[0] -eq 'red4ext') { return $parts[2] }
    return $null
}

# A diagnostic is a BLOCK, and its header line only says where:
#
#   [ERROR - <date>] [UNRESOLVED_REF] At C:\...\Atone_yml.reds:4:1:
#   @addMethod(TweakDBManager)
#   ^^^^^^^^^^^^^^^^^^^^^^^^^^
#   unresolved reference 'TweakDBManager'
#
# The words a person can act on are the last line before the blank one.
$lines = $text -split "\r?\n"
$diag = for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -notmatch '^\[(ERROR|WARN)[^\]]*\]\s*(?:\[([A-Z_]+)\]\s*)?(.*)$') { continue }
    $level = $Matches[1]; $code = $Matches[2]; $head = $Matches[3].Trim()
    $file = $null; $where = $null
    if ($head -match '^At (.+?\.reds):(\d+):(\d+):?') { $file = $Matches[1]; $where = "$(Split-Path -Leaf $Matches[1]):$($Matches[2])" }
    $detail = $null
    for ($j = $i + 1; $j -lt [Math]::Min($lines.Count, $i + 12); $j++) {
        $l = $lines[$j]
        if (-not $l.Trim() -or $l -match '^\[(ERROR|WARN|INFO)') { break }
        if ($l -notmatch '^\s*\^+\s*$') { $detail = $l.Trim() }
    }
    $msg = if ($file -and $detail) { $detail } else { $head }
    [pscustomobject]@{
        Level   = $level
        Code    = $code
        File    = $file
        Where   = $where
        Mod     = Get-Owner $file
        Message = $msg
        Header  = $head
    }
}
# The same line reaches both the log and the console; count it once.
$seen = @{}
$diag = @($diag | Where-Object { $_.Message -notmatch '^REDScript compilation has failed' } | Where-Object {
    $k = "$($_.Level)|$($_.Code)|$($_.Header)|$($_.Message)"
    if ($seen.ContainsKey($k)) { $false } else { $seen[$k] = 1; $true }
})
$errors   = @($diag | Where-Object Level -eq 'ERROR')
$warnings = @($diag | Where-Object Level -eq 'WARN')

# 0xC00000FD as a signed 32-bit exit code.
$stackOverflow = ($exit -eq -1073741571) -or ($text -match 'has overflowed its stack')
$ok = (-not $timedOut) -and (-not $stackOverflow) -and $errors.Count -eq 0 -and (Test-Path -LiteralPath $bundle)
$verdict = if ($timedOut) { 'TIMEOUT' } elseif ($stackOverflow) { 'CRASHED' } elseif ($ok) { 'OK' } else { 'FAILED' }

$result = [pscustomobject]@{
    GameRoot     = $GameRoot
    Verdict      = $verdict
    Route        = if ($mode -eq 'api') { 'scc_lib (dialog off)' } else { 'scc.exe (timeout)' }
    ExitCode     = $exit
    Seconds      = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    FilesMirrored = $mirrored
    PluginRoots  = @($pluginRoots | ForEach-Object { Split-Path -Leaf $_ })
    Errors       = $errors
    Warnings     = $warnings
    OwnersFrom   = $ownerSource
    WorkDir      = if ($Keep -or -not $made) { $WorkDir } else { $null }
}

if ($made -and -not $Keep) { Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue }

if ($Json) {
    $result | ConvertTo-Json -Depth 5
} else {
    $color = @{ OK = 'Green'; FAILED = 'Red'; CRASHED = 'Red'; TIMEOUT = 'Yellow' }[$verdict]
    Write-Host ("redscript compile: {0}  ({1} error(s), {2} warning(s), {3}s)" -f $verdict, $errors.Count, $warnings.Count, $result.Seconds) -ForegroundColor $color
    Write-Host ("  via {0}; {1} .reds mirrored from r6\scripts; plugin roots: {2}" -f $result.Route, $mirrored, $(if ($pluginRoots) { ($result.PluginRoots -join ', ') } else { 'none' })) -ForegroundColor DarkGray
    if ($timedOut) {
        Write-Host "  scc did not finish in $TimeoutSeconds s and was killed. On failure it can raise a modal dialog and wait; re-run with -Keep and read scc.out.txt." -ForegroundColor Yellow
    }
    if ($stackOverflow) {
        Write-Host '  scc OVERFLOWED ITS STACK. That ends the compile before any diagnostic, so the error count above means nothing.' -ForegroundColor Red
        Write-Host '  Usual cause: a very long fluent call chain (.AddTarget(...) x100+). Base wiki: /engine/long-method-chains-overflow-the-compiler' -ForegroundColor Red
    }
    if ($errors.Count) {
        Write-Host ''
        Write-Host "errors by mod (owners from: $ownerSource):" -ForegroundColor Cyan
        foreach ($g in ($errors | Group-Object { if ($_.Mod) { $_.Mod } else { '(unknown)' } } | Sort-Object Count -Descending)) {
            Write-Host ("  {0,4}  {1}" -f $g.Count, $g.Name)
            foreach ($e in ($g.Group | Select-Object -First 3)) {
                Write-Host ("          [{0}] {1}  {2}" -f $e.Code, $e.Where, $e.Message) -ForegroundColor DarkGray
            }
        }
    }
    if ($result.WorkDir) { Write-Host "  sandbox kept: $($result.WorkDir)" -ForegroundColor DarkGray }
}

if ($ok) { exit 0 }
exit 1
