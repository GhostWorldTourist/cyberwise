# Watch-CrashDump.ps1 -- catch the exception the game swallows, and name the module.
#
#     .\Watch-CrashDump.ps1 -GameRoot '<path>'            # wait, attach, capture
#     .\Watch-CrashDump.ps1 -GameRoot '<path>' -Status
#
# WHY THIS EXISTS, AND WHY THE OBVIOUS ROUTE DOES NOT WORK
#
# Cyberpunk 2077 installs its own unhandled-exception filter. It catches the
# fault, writes CrashInfo.json, and exits cleanly - so from Windows' point of
# view nothing crashed. That is why Windows Error Reporting never fires for it
# and why %LOCALAPPDATA%\CrashDumps holds dumps for every other app on the
# machine and none for this one. Turning on WER LocalDumps does not help: the
# game's handler runs first and there is nothing left to report.
#
# A DEBUGGER SEES THE EXCEPTION FIRST. That is the whole trick. Attached, cdb
# gets the first-chance exception before the game's filter, so we can record the
# faulting module and stack and THEN hand it back with `gn` - the game carries
# on exactly as it would have, writes its own CrashInfo.json, and dies. Nothing
# is prevented and nothing is hidden; we just get to look on the way past.
#
# WHAT IT WRITES, and why not a full dump
#
# A full dump (`.dump /ma`) of this game is the size of its private working set -
# measured at 27-30 GB on this install. That is not a diagnostic, it is a disk
# problem. The stack, the module list and !analyze's verdict are what actually
# name a culprit, and they cost kilobytes. A MINIdump is written alongside for
# anything that needs revisiting.
#
# LIMITS, stated up front:
#   - It catches ACCESS VIOLATIONS. A crash that is not an AV (a fail-fast, a
#     stack overflow, a pure abort) will not trip this and the log will say so.
#   - First-chance means benign, handled AVs are also caught. Some engines throw
#     those routinely. If the log fills with them, the answer is not to widen the
#     filter but to read which one immediately precedes the process exiting.
#   - Attaching a debugger changes timing. A crash that depends on a race may
#     move or disappear. That is worth knowing before concluding it is "fixed".

[CmdletBinding()]
param(
    [string] $GameRoot,
    [string] $Dir,
    [string] $SymbolCache,

    # How long to wait for the game to appear before giving up.
    [int] $WaitMinutes = 120,

    # Attach to a game that is ALREADY running rather than waiting for a new one.
    [switch] $AttachNow,

    # The process to watch. Exists so this tool can be exercised against a
    # program that faults ON PURPOSE - a capture path that has never been shown
    # to catch anything is a capture path nobody should trust.
    [string] $ProcessName = 'Cyberpunk2077',

    # Keep going after the game exits, waiting for the next launch. A capture
    # tool that has to be remembered before every session is a capture tool that
    # is not running on the day it was needed - which is exactly what happened:
    # the crash this was built for arrived while nothing was attached.
    [switch] $Loop,

    [switch] $Status
)

# --- upstream guard ---------------------------------------------------------
# Advisory, and only that: silent while this copy matches what shipped, one
# short line when it does not, and it never blocks or changes an exit code.
$cwGuard = Join-Path $PSScriptRoot '..\..\cyberwise\tools\UpstreamGuard.ps1'
if (Test-Path -LiteralPath $cwGuard) { try { . $cwGuard; Invoke-CwStartupGuard } catch { } }

$ErrorActionPreference = 'Stop'

# $PSScriptRoot is EMPTY inside a param default on Windows PowerShell 5.1 when
# the script is run with -File or dot-sourced. Resolve here instead.
# See cyberwise/references/environment.md.
if (-not $Dir) {
    $Dir = Join-Path $env:USERPROFILE 'Saved Games\CD Projekt Red\Cyberpunk 2077\Cyberwise\crash-dumps'
}
if (-not $SymbolCache) { $SymbolCache = Join-Path $Dir '_symbols' }

# ------------------------------------------------------------------ the debugger --

# cdb ships inside the WinDbg package. The WindowsApps alias (cdbX64.exe) is on
# PATH for interactive shells but is an execution-alias reparse point, which some
# hosts refuse to launch - so prefer the real binary and fall back to the alias.
function Find-Cdb {
    $candidates = @()
    $pkg = Get-ChildItem 'C:\Program Files\WindowsApps' -Directory -Filter 'Microsoft.WinDbg_*' -ErrorAction SilentlyContinue |
           Sort-Object Name -Descending
    foreach ($p in $pkg) { $candidates += (Join-Path $p.FullName 'amd64\cdb.exe') }
    # The Windows SDK's Debugging Tools install here, not in WindowsApps. The
    # test suite looked here and this did not, so on a machine with only the
    # SDK (every GitHub Windows runner) the test armed the catcher and the
    # catcher threw - which killed the release workflow for three months.
    if (${env:ProgramFiles(x86)}) { $candidates += (Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Debuggers\x64\cdb.exe') }
    $candidates += (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\cdbX64.exe')
    $candidates += 'cdb.exe'
    foreach ($c in $candidates) {
        if ($c -eq 'cdb.exe') {
            $cmd = Get-Command cdb.exe -ErrorAction SilentlyContinue
            if ($cmd) { return $cmd.Source }
        } elseif (Test-Path -LiteralPath $c) { return $c }
    }
    return $null
}

$cdb = Find-Cdb
if ($Status) {
    Write-Host "cdb        $(if ($cdb) { $cdb } else { 'NOT FOUND - install with: winget install Microsoft.WinDbg' })"
    Write-Host "dump dir   $Dir"
    $g = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
    Write-Host "game       $(if ($g.Count) { "running (pid $($g[0].Id))" } else { 'not running' })"
    $me = $PID
    $att = @(Get-CimInstance Win32_Process -Filter "Name='cdb.exe'" -ErrorAction SilentlyContinue |
             Where-Object { $_.ProcessId -ne $me })
    Write-Host "debugger   $(if ($att.Count) { "attached (pid $($att[0].ProcessId))" } else { 'not attached' })"
    exit 0
}

if (-not $cdb) {
    throw "cdb.exe not found. Install it with:  winget install --id Microsoft.WinDbg"
}

New-Item -ItemType Directory -Path $Dir -Force | Out-Null
New-Item -ItemType Directory -Path $SymbolCache -Force | Out-Null

# ------------------------------------------------------------------ wait for it --

# One pass = wait for the game, attach, capture until it exits. With -Loop this
# repeats for ever, so the debugger is armed for every session rather than for
# the one somebody remembered to arm it for.
function Get-GamePid {
    $p = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
    if ($p.Count) { return $p[0].Id }
    return $null
}

# THIS GUARD IS FOR A PERSON, AND AN AUTOMATED HOST MUST PASS -AttachNow.
#
# Attaching to a session already underway misses everything that happened
# before now, so a human is made to say they meant it. A host has nothing to
# declare and no way to answer, so the tray always passes -AttachNow - and
# without it, arming while the game is up is impossible. That combination went
# unnoticed for two days: the tray launched without the flag, hit this exit,
# and reported "not armed" with no reason given.
#
# Note what -AttachNow does NOT do: it does not skip the wait below. With no
# game running it is a no-op, which is why a host can pass it unconditionally.
# -Loop NOW ACTUALLY LOOPS, WHICH IT NEVER DID.
#
# For its entire life this script did one pass and stopped. `-Loop` printed
# "waiting for the next launch" after the game exited and then the process
# terminated - so the message was not merely useless, it was false, and anybody
# reading it believed the debugger was armed when nothing was running.
#
# That single defect is behind most of the missing evidence on this install: the
# catcher was armed by hand, caught at most one session, died silently, and had
# to be started again. Every "why was nothing recorded?" traces back here.
#
# The pass is now a real do/while. Between passes it returns to waiting, so one
# arming covers every launch until somebody stops it.
$pass = 0
do {
    $pass++
    $gamePid = Get-GamePid

    # The already-running guard is for a PERSON, and only on the first pass.
    # After that, a running game is precisely what we have been waiting for -
    # refusing it would make the loop unable to do its job.
    if ($pass -eq 1 -and $gamePid -and -not $AttachNow) {
        Write-Warning "$ProcessName is already running (pid $gamePid)."
        Write-Warning "Attaching to a session that is already underway is fine, but pass -AttachNow to say so."
        exit 2
    }

    if (-not $gamePid) {
        if ($Loop) {
            Write-Host "waiting for $ProcessName - start it whenever (Ctrl+C to stop watching)" -ForegroundColor Cyan
        } else {
            Write-Host "waiting for $ProcessName (up to $WaitMinutes min) - start it now" -ForegroundColor Cyan
        }
        # WITH -Loop THERE IS NO DEADLINE. A wait that expires is how the
        # catcher used to die overnight: armed at 02:20 with a 600 minute
        # window, gone by lunchtime, and silent about it. A watcher meant to
        # cover "every session from now on" cannot have an expiry.
        $deadline = if ($Loop) { [datetime]::MaxValue } else { (Get-Date).AddMinutes($WaitMinutes) }
        while (-not $gamePid -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 3
            $gamePid = Get-GamePid
        }
        if (-not $gamePid) { Write-Warning "game never appeared; nothing to attach to"; exit 1 }
    }

    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $log   = Join-Path $Dir "cdb-$stamp.log"
    $dump  = Join-Path $Dir "av-$stamp.dmp"

# ------------------------------------------------------------------- the script --
#
# `gn` is the load-bearing word: GO, exception NOT handled. It hands the fault
# straight back to the game's own filter, so the game behaves exactly as it does
# without a debugger - same CrashInfo.json, same exit. We only read on the way
# past. Using `gh` instead would swallow the fault and change what the game does,
# which would be lying to the thing we are trying to measure.
#
# `k 60` is capped rather than `k` because a corrupted stack can otherwise walk
# for thousands of frames and bury the useful part.
# PATHS INSIDE THE sxe -c "..." STRING USE FORWARD SLASHES, and this is not a
# style choice. cdb treats backslash as an escape inside a quoted command, so a
# Windows path arrives mangled - the first test wrote "C:Users<TAB>ohuw..." and
# .dump failed with Win32 error 123. Forward slashes survive, Windows accepts
# them, and the quotes are escaped so a path containing spaces - which the
# default one does, "Saved Games" - is still passed as a single argument.
$dumpCdb = '\"' + $dump.Replace([char]92, [char]47) + '\"'

# FIRST CHANCE IS NOT ENOUGH, and assuming it was cost a real capture.
#
# On 2026-09-10 the game faulted while cdb was still attaching: the log shows the
# access violation reported BEFORE this command file had run at all. By the time
# `sxe ... av` armed, the exception was past its first chance, so `g` resumed
# straight into the second chance and the process died with the handler never
# firing. Fifteen megabytes of log and no stack, no !analyze, no minidump - the
# only surviving evidence was the single disassembly line cdb prints by default.
#
# Two fixes, both cheap, and neither clever enough to be fragile:
#
#   -c2  gives the same capture block a SECOND-CHANCE handler. A fault already
#        in flight when we attach is then still recorded on its way out.
#
#   The attach-context block below runs unconditionally, before arming. If we
#        attached into a fault it captures it right there; if we attached into a
#        healthy process it costs a few KB of registers and a short stack. That
#        asymmetry is the whole argument for doing it always rather than trying
#        to detect the case - detection here needs cdb scripting that is easy to
#        get subtly wrong and impossible to test without a live fault.
$capture = '.echo ==CW_AV==; .time; .echo --- faulting module ---; lmv a @rip; .echo --- stack ---; k 60; .echo --- registers ---; r; .echo --- analyze ---; !analyze -v; .echo --- writing minidump ---; .dump /m ' + $dumpCdb + '; .echo ==CW_AV_END=='

$cmds = @"
.echo ==CW== attached $stamp
.sympath srv*$SymbolCache*https://msdl.microsoft.com/download/symbols
.reload
.echo ==CW== attach context
.lastevent
r
k 20
.echo ==CW== attach context end
sxe -c "$capture; gn" -c2 "$capture; gn" av
.echo ==CW== armed, running
g
q
"@

$cmdFile = Join-Path $Dir "cdb-$stamp.txt"
[System.IO.File]::WriteAllText($cmdFile, $cmds, (New-Object System.Text.UTF8Encoding($false)))

Write-Host "attaching cdb to pid $gamePid" -ForegroundColor Green
Write-Host "  log   $log" -ForegroundColor DarkGray
Write-Host "  dump  $dump (written only if an access violation occurs)" -ForegroundColor DarkGray
Write-Host "  the game is handed every fault back untouched - it will still crash exactly as it would have" -ForegroundColor DarkGray

# NO -g, AND THAT IS THE WHOLE POINT.
#
# `-g` skips the initial attach breakpoint, and `-cf` only executes AT a break.
# Together they mean the command file never runs on a healthy attach: cdb sits
# there logging module loads with nothing armed, and when the fault finally
# arrives there is no handler to catch it. Measured 2026-09-10 - a 5 MB log with
# zero `0:` prompts and not one `==CW==` marker, on a session that ended in the
# crash it was attached to catch.
#
# It looked like it worked before only by accident: if something faults BEFORE
# the arming would have happened, that fault breaks cdb in, the command file
# runs at that break, and the handler is armed in time for the next one. So the
# capture path appeared to work in exactly the case where it was needed least.
#
# Without -g, cdb breaks on attach, runs the file, and the file's trailing `g`
# resumes the process. The pause is momentary and the arming is guaranteed.
#
# -G   still set: do not break on process exit, so a clean quit is not a stop.
    & $cdb -p $gamePid -G -logo $log -cf $cmdFile

    Write-Host ''
    if (Test-Path -LiteralPath $log) {
        $txt = Get-Content -LiteralPath $log -Raw
        if ($txt -match '==CW_AV==') {
            Write-Host "ACCESS VIOLATION captured. The faulting module is the first thing to read:" -ForegroundColor Yellow
            Write-Host "  $log" -ForegroundColor Yellow
        } else {
            Write-Host "no access violation was seen before the process ended." -ForegroundColor Cyan
            Write-Host "That is a finding, not a failure: this crash is not an AV, so it is" -ForegroundColor DarkGray
            Write-Host "something else - a fail-fast, an abort, or a clean exit path." -ForegroundColor DarkGray
        }
    }

    if ($Loop) {
        # A short pause before re-arming. The game's process can linger for a
        # moment after cdb detaches, and re-attaching to a dying pid wastes a
        # pass and writes a confusing log.
        Start-Sleep -Seconds 5
        Write-Host 'game exited - re-arming for the next launch' -ForegroundColor Cyan
    }
} while ($Loop)
