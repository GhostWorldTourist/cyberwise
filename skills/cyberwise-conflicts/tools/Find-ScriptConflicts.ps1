# Find-ScriptConflicts.ps1 -- which mods fight over the same method, and who loses.
#
#     .\Find-ScriptConflicts.ps1 -GameRoot '<path>'
#     .\Find-ScriptConflicts.ps1 -GameRoot '<path>' -All
#     .\Find-ScriptConflicts.ps1 -GameRoot '<path>' -Json out.json
#
# WHAT THIS IS
#
# The archive layer has a load order you can read. The SCRIPT layer does not -
# redscript merges every mod's annotations into one compiled bundle, and the
# result is decided by rules nothing on disk states. This reads those rules off
# the source and says who actually runs.
#
# It finds three things, in descending order of how much damage they do:
#
#   1. TRUNCATED WRAP CHAINS. An @wrapMethod whose body never calls
#      wrappedMethod() is an @replaceMethod in all but name. The compiler says
#      NOTHING about it. Everything further inside the chain - other mods' wraps,
#      and the base game's own body - silently never runs.
#
#   2. REPLACEMENT COLLISIONS. Two mods @replaceMethod the same method. Last one
#      by compile order wins outright; the other is dead code and its author has
#      no way to find out.
#
#   3. REPLACE-UNDER-WRAP. One mod replaces a method that another mod wraps. The
#      wraps still run, but they now call into the replacement instead of the
#      base game. Usually intended, occasionally the explanation for "my mod
#      works except when X is installed".
#
# WHY ORDER IS THE WHOLE ANSWER, AND WHY A CENSUS IS NOT
#
# redscript builds a wrap chain in COMPILE ORDER. The LAST file compiled is the
# OUTERMOST link: it runs first, and wrappedMethod() steps one link inward,
# ending at the base-game body. So a truncated wrap destroys everything INSIDE
# it and nothing outside it.
#
# That makes position decisive. Measured on one install, 2026-09-16: 36
# truncated wraps, of which 6 were on methods another mod also wrapped, and of
# those only ONE actually destroyed another mod's code. The other 30 lose only
# the base-game body. A tool that reported all 36 as bugs would be wrong 35
# times out of 36 about the thing that matters.
#
# The one real case, for calibration:
#
#     PlayerPuppet.UnregisterInterestingFactsListeners
#       1345  WannabeEdgerunner          calls wrappedMethod   outermost, runs first
#        387  Dogtags ArchiveXL          TRUNCATES             <- chain stops here
#         95  Bullet necklace ArchiveXL  TRUNCATES             never runs
#              (base game body)                                never runs
#
# Note which truncator did the damage: the OUTERMOST one reached, not the first
# one you find by reading files in alphabetical order.
#
# WHERE COMPILE ORDER COMES FROM
#
# The redscript log lists every file it compiled, in the order it compiled them.
# That is the real order and this tool reads it. Without the log we fall back to
# a directory walk, which is usually right and occasionally not - the tool says
# which one it used, because a verdict about who wins is only as good as the
# order it was computed from.
#
# WHAT THIS DOES NOT CLAIM
#
# These are properties of the source text. They are true whether or not the game
# ever crashes, and finding one is NOT evidence that it caused a crash you are
# chasing. On the install this was built against, no mod was over-represented in
# the crash corpus once the base rate was accounted for. Treat a finding here as
# "this code does not run", which is exact, and resist promoting it to "this is
# your crash", which is not.

[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $GameRoot,

    # Defaults to <GameRoot>\r6\scripts.
    [string] $ScriptsDir,

    # Defaults to <GameRoot>\r6\logs\redscript_rCURRENT.log. This is only read
    # for the compile ORDER, never for errors.
    [string] $CompileLog,

    # Also list truncated wraps that cost only the base-game body, and methods
    # only one mod touches. Off by default: burying the one chain that kills
    # another mod under thirty that do not is how the real finding gets missed.
    [switch] $All,

    # Write the full result set here as JSON, for diffing across mod updates.
    [string] $Json
)

# --- upstream guard ---------------------------------------------------------
# Advisory, and only that: silent while this copy matches what shipped, one
# short line when it does not, and it never blocks or changes an exit code.
# Rationale, and why it is deliberately not a PreToolUse hook: UpstreamGuard.ps1.
$cwGuard = Join-Path $PSScriptRoot '..\..\cyberwise\tools\UpstreamGuard.ps1'
if (Test-Path -LiteralPath $cwGuard) { try { . $cwGuard; Invoke-CwStartupGuard } catch { } }


$ErrorActionPreference = 'Stop'

if (-not $ScriptsDir) { $ScriptsDir = Join-Path $GameRoot 'r6\scripts' }
if (-not $CompileLog) { $CompileLog = Join-Path $GameRoot 'r6\logs\redscript_rCURRENT.log' }
if (-not (Test-Path -LiteralPath $ScriptsDir)) { throw "No scripts folder at $ScriptsDir" }

# ---------------------------------------------------------------- parsing --

function Remove-CwRedsNoise {
    <#
        Blank out comments and string literals so braces inside them cannot
        desync the brace matcher. Length is preserved - every removed character
        becomes a space, and newlines are kept - so offsets into the result
        still map to line numbers in the original.

        A regex cannot do this correctly: it has no way to know whether a `//`
        is a comment or sits inside a string, and getting that wrong silently
        truncates a method body, which turns into a fabricated finding rather
        than an error.
    #>
    param([string] $Text)

    $out = [System.Text.StringBuilder]::new($Text.Length)
    $i = 0
    $n = $Text.Length
    while ($i -lt $n) {
        $c    = $Text[$i]
        $next = if ($i + 1 -lt $n) { $Text[$i + 1] } else { [char]0 }

        if ($c -eq '/' -and $next -eq '/') {
            while ($i -lt $n -and $Text[$i] -ne "`n") { [void]$out.Append(' '); $i++ }
        }
        elseif ($c -eq '/' -and $next -eq '*') {
            while ($i -lt $n -and -not ($Text[$i] -eq '*' -and $i + 1 -lt $n -and $Text[$i + 1] -eq '/')) {
                [void]$out.Append($(if ($Text[$i] -eq "`n") { "`n" } else { ' ' })); $i++
            }
            for ($k = 0; $k -lt [Math]::Min(2, $n - $i); $k++) { [void]$out.Append(' '); $i++ }
        }
        elseif ($c -eq '"') {
            [void]$out.Append(' '); $i++
            while ($i -lt $n) {
                if ($Text[$i] -eq [char]92) {            # backslash escape
                    [void]$out.Append(' '); $i++
                    if ($i -lt $n) { [void]$out.Append(' '); $i++ }
                    continue
                }
                if ($Text[$i] -eq '"') { [void]$out.Append(' '); $i++; break }
                [void]$out.Append($(if ($Text[$i] -eq "`n") { "`n" } else { ' ' })); $i++
            }
        }
        else { [void]$out.Append($c); $i++ }
    }
    $out.ToString()
}

function Get-CwBraceBody {
    <# The brace-matched {...} that follows $Start. Empty string if there is none. #>
    param([string] $Text, [int] $Start)

    $open = $Text.IndexOf('{', $Start)
    if ($open -lt 0) { return '' }
    $depth = 0
    for ($j = $open; $j -lt $Text.Length; $j++) {
        if     ($Text[$j] -eq '{') { $depth++ }
        elseif ($Text[$j] -eq '}') {
            $depth--
            if ($depth -eq 0) { return $Text.Substring($open, $j - $open + 1) }
        }
    }
    $Text.Substring($open)
}

# ------------------------------------------------------------ compile order --

# Map each scripts-relative .reds path to the position redscript compiled it at.
# Relative paths in the log are relative to the compile target; absolute ones are
# the framework roots under red4ext\plugins and are deliberately skipped - they
# are not mods and never carry mod annotations.
$order      = @{}
$orderSource = 'directory walk (redscript log not found)'
if (Test-Path -LiteralPath $CompileLog) {
    $idx     = 0
    $started = $false
    foreach ($line in [System.IO.File]::ReadLines($CompileLog)) {
        if (-not $started) {
            if ($line -match 'Compiling files in') { $started = $true }
            continue
        }
        if ($line.StartsWith('[')) { break }      # first log record ends the list
        $s = $line.Trim()
        if (-not $s.ToLower().EndsWith('.reds')) { continue }
        if ($s.Length -gt 2 -and $s[1] -eq ':')  { continue }   # absolute = framework root
        $order[$s.Replace('/', '\').ToLower()] = $idx
        $idx++
    }
    if ($order.Count) { $orderSource = "redscript log ($($order.Count) files)" }
}

$files = Get-ChildItem -LiteralPath $ScriptsDir -Filter '*.reds' -Recurse -File
if (-not $files) { throw "No .reds under $ScriptsDir" }

# Fall back to the walk order when the log gave us nothing.
if (-not $order.Count) {
    $i = 0
    foreach ($f in ($files | Sort-Object FullName)) {
        $order[$f.FullName.Substring($ScriptsDir.Length).TrimStart([char]92).ToLower()] = $i; $i++
    }
}

function Get-CwOrderIndex {
    param([string] $Rel)
    $k = $Rel.ToLower()
    if ($order.ContainsKey($k)) { return $order[$k] }
    -1      # compiled from somewhere we cannot see; sorts innermost, flagged below
}

# ------------------------------------------------------------------- scan --

$annot = [regex]'@(wrapMethod|replaceMethod|replaceGlobal|addMethod|addField)\s*\(([^)]*)\)'

# Name AND parameter list, because redscript dispatches on the full signature and
# OVERLOADS ARE NOT THE SAME METHOD. Keying on the bare name made this tool
# report InventoryAdjustmentsHub as truncating its own wrap, when in fact it
# wraps two different overloads of ItemTooltipModController.SetData - one taking
# MinimalItemTooltipModAttachmentData, one taking UIInventoryItemModAttachment -
# each exactly once. A fabricated ACTIVE finding, caught only by opening the file.
# The same mistake would invent collisions between two mods replacing different
# overloads, which is the more likely way it would have gone unnoticed.
$funcSig = [regex]'func\s+([A-Za-z_]\w*)\s*\(([^)]*)\)'

function Get-CwSignatureKey {
    <#
        "Target.Method(type, type)" - parameter NAMES dropped, types kept, so two
        authors who spell the same signature differently still collide, and two
        genuine overloads still separate.
    #>
    param([string] $Target, [string] $Method, [string] $Params)

    $types = @()
    foreach ($p in ($Params -split ',')) {
        $p = $p.Trim()
        if (-not $p) { continue }
        $colon = $p.IndexOf(':')
        $types += $(if ($colon -ge 0) { $p.Substring($colon + 1).Trim() } else { $p })
    }
    "$Target.$Method($($types -join ', '))"
}

$wraps    = @{}   # "Target.Method" -> list of links
$replaces = @{}   # "Target.Method" -> list of claimants

foreach ($f in $files) {
    $rel = $f.FullName.Substring($ScriptsDir.Length).TrimStart([char]92)
    $mod = $rel.Split([char]92)[0]
    $raw = [System.IO.File]::ReadAllText($f.FullName)
    $txt = Remove-CwRedsNoise -Text $raw

    foreach ($m in $annot.Matches($txt)) {
        $kind   = $m.Groups[1].Value
        $target = $m.Groups[2].Value.Trim()
        if (-not $target) { continue }

        $tail = $txt.Substring($m.Index + $m.Length,
                               [Math]::Min(400, $txt.Length - $m.Index - $m.Length))
        $fm = $funcSig.Match($tail)
        if (-not $fm.Success) { continue }   # no signature = nothing to compare
        $method = $fm.Groups[1].Value
        $key    = Get-CwSignatureKey -Target $target -Method $method -Params $fm.Groups[2].Value

        if ($kind -eq 'wrapMethod') {
            $body = Get-CwBraceBody -Text $txt -Start ($m.Index + $m.Length)
            if (-not $wraps.ContainsKey($key)) { $wraps[$key] = @() }
            $wraps[$key] += [pscustomobject]@{
                Mod       = $mod
                File      = $rel
                Index     = Get-CwOrderIndex -Rel $rel
                Truncates = ($body -notmatch 'wrappedMethod')
                Line      = ($raw.Substring(0, $m.Index) -split "`n").Count
            }
        }
        elseif ($kind -in @('replaceMethod', 'replaceGlobal')) {
            if (-not $replaces.ContainsKey($key)) { $replaces[$key] = @() }
            $replaces[$key] += [pscustomobject]@{
                Mod   = $mod
                File  = $rel
                Index = Get-CwOrderIndex -Rel $rel
                Line  = ($raw.Substring(0, $m.Index) -split "`n").Count
            }
        }
    }
}

# --------------------------------------------------------------- analysis --

$findings = @()

# 1. wrap chains
foreach ($key in $wraps.Keys) {
    $links = @($wraps[$key] | Sort-Object Index)     # ascending: innermost first
    $truncators = @($links | Where-Object Truncates)
    if (-not $truncators) { continue }

    # Walk from OUTERMOST inward; the first truncator reached stops the chain.
    $cut = -1
    for ($p = $links.Count - 1; $p -ge 0; $p--) {
        if ($links[$p].Truncates) { $cut = $p; break }
    }
    $killed = @()
    if ($cut -gt 0) { $killed = @($links[0..($cut - 1)] | ForEach-Object { $_.Mod } | Select-Object -Unique) }

    $findings += [pscustomobject]@{
        Kind     = 'truncated-wrap'
        Severity = $(if ($killed.Count) { 'ACTIVE' } else { 'base-only' })
        Method   = $key
        Links    = $links
        Killed   = $killed
        Detail   = $(if ($killed.Count) {
                        "chain stops at $($links[$cut].Mod); DEAD: $($killed -join ', '), plus the base-game body"
                    } else {
                        "base-game body never runs; every mod wrap still does"
                    })
    }
}

# 2. replacement collisions
foreach ($key in $replaces.Keys) {
    $claim = @($replaces[$key] | Sort-Object Index)
    $mods  = @($claim | ForEach-Object { $_.Mod } | Select-Object -Unique)
    if ($mods.Count -lt 2) { continue }
    $winner = $claim[-1].Mod
    $findings += [pscustomobject]@{
        Kind     = 'replace-collision'
        Severity = 'ACTIVE'
        Method   = $key
        Links    = $claim
        Killed   = @($mods | Where-Object { $_ -ne $winner })
        Detail   = "last by compile order wins: $winner; dead: $(($mods | Where-Object { $_ -ne $winner }) -join ', ')"
    }
}

# 3. replace under wrap - informational, and usually fine
foreach ($key in $replaces.Keys) {
    if (-not $wraps.ContainsKey($key)) { continue }
    $rmods = @($replaces[$key] | ForEach-Object { $_.Mod } | Select-Object -Unique)
    $wmods = @($wraps[$key]    | ForEach-Object { $_.Mod } | Select-Object -Unique)
    $findings += [pscustomobject]@{
        Kind     = 'replace-under-wrap'
        Severity = 'note'
        Method   = $key
        Links    = @($replaces[$key] + $wraps[$key] | Sort-Object Index)
        Killed   = @()
        Detail   = "replaced by $($rmods -join ', '); wrapped by $($wmods -join ', ') - the wraps now call the replacement, not the base game"
    }
}

# ----------------------------------------------------------------- output --

$rank = @{ 'ACTIVE' = 0; 'base-only' = 1; 'note' = 2 }
$findings = @($findings | Sort-Object @{ E = { $rank[$_.Severity] } }, Method)

$shown = if ($All) { $findings } else { @($findings | Where-Object Severity -eq 'ACTIVE') }

Write-Host ''
Write-Host "Script conflicts" -ForegroundColor Cyan
Write-Host ("  scripts     : {0} .reds in {1}" -f $files.Count, $ScriptsDir)
Write-Host ("  order from  : {0}" -f $orderSource)
if ($order.Values -contains -1 -or ($findings.Links | Where-Object Index -eq -1)) {
    Write-Host "  NOTE: some files were not in the compile order; they sort innermost and their verdicts are weaker." -ForegroundColor DarkYellow
}
Write-Host ("  findings    : {0} active, {1} base-only, {2} note" -f
    @($findings | Where-Object Severity -eq 'ACTIVE').Count,
    @($findings | Where-Object Severity -eq 'base-only').Count,
    @($findings | Where-Object Severity -eq 'note').Count)
Write-Host ''

if (-not $shown) {
    Write-Host '  nothing is destroying another mod' -ForegroundColor Green
    if (-not $All) { Write-Host '  (-All also lists base-only truncations and informational notes)' -ForegroundColor DarkGray }
}

foreach ($fd in $shown) {
    $col = switch ($fd.Severity) { 'ACTIVE' { 'Red' } 'base-only' { 'DarkYellow' } default { 'DarkGray' } }
    Write-Host ("[{0}] {1}  {2}" -f $fd.Severity, $fd.Kind, $fd.Method) -ForegroundColor $col
    foreach ($l in ($fd.Links | Sort-Object Index -Descending)) {
        $state = if ($fd.Kind -eq 'truncated-wrap') {
                     if ($l.Truncates) { 'TRUNCATES' } else { 'calls wrappedMethod' }
                 } else { 'replaces' }
        $dead = if ($fd.Killed -contains $l.Mod) { '   <- never runs' } else { '' }
        Write-Host ("    {0,6}  {1,-34} {2}{3}" -f $l.Index, $l.Mod, $state, $dead)
    }
    Write-Host ("    -> {0}" -f $fd.Detail)
    Write-Host ''
}

if ($Json) {
    # No BOM: Set-Content -Encoding UTF8 writes one under Windows PowerShell 5.1
    # and not under 7, and anything reading this back with ConvertFrom-Json on
    # 5.1 would then see an empty file rather than an error.
    [System.IO.File]::WriteAllText($Json,
        (($findings | ConvertTo-Json -Depth 8) + "`n"),
        (New-Object System.Text.UTF8Encoding($false)))
    Write-Host ("wrote {0}" -f $Json) -ForegroundColor Green
}

if (@($findings | Where-Object Severity -eq 'ACTIVE').Count) { exit 1 }
exit 0
