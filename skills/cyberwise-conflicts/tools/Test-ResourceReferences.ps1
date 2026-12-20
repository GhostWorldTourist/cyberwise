# Test-ResourceReferences.ps1 -- .xl files that point at resources nobody ships.
#
#     .\Test-ResourceReferences.ps1 -GameRoot '<path>'
#     .\Test-ResourceReferences.ps1 -GameRoot '<path>' -All
#     .\Test-ResourceReferences.ps1 -GameRoot '<path>' -Json out.json
#
# WHAT THIS IS
#
# An `.xl` is a list of promises about resources: patch THIS mesh, extend THAT
# entity, add this appearance to that character. If a path it names does not
# exist - anywhere, in the base game or in any installed archive - the promise
# is quietly dropped. ArchiveXL logs a line and moves on, and the mod appears
# installed and working while part of it does nothing at all.
#
# The commonest cause is not a typo. It is a **missing dependency**: a mod
# patches entities that belong to another mod, that other mod is not installed,
# and nothing tells you. Measured on this install: a Clouds nude patch names
# three `didicall\*.ent` files from a mod that was never installed, so 3 of its
# 9 patches are dead and four dolls keep vanilla appearance. Nothing in the mod
# manager suggests anything is wrong.
#
# HOW A PATH IS CHECKED
#
# A resource exists if it is in EITHER of the two places resources come from:
#
#   1. the base game - a path the vendored table marks SHIPPED (VanStorm's
#      resource-path database, see data/ATTRIBUTION.md). A path the table
#      merely KNOWS - cut content, a source asset, a file a patch removed - is
#      not in the game, and a reference to it is as dangling as a typo. The
#      2.31 table could not tell the two apart, so this tool used to pass them.
#   2. any installed .archive - read out of the archive indices directly
#
# A path in neither is dangling. That is a fact about the install, not about the
# mod: the same `.xl` on a machine with the dependency present is fine, which is
# why this is a per-install check and not something an author can fix for you.
#
# POSITION IN THE FILE DECIDES WHETHER A PATH SHOULD EXIST
#
# This is the whole difficulty, and getting it wrong produces confident nonsense.
# The first build of this tool lifted every path out with one regex and reported
# **617 dangling references, 519 of them from a single working mod**. All 519
# were fine. They were `link:` entries.
#
#     resource:
#       patch:
#         didicall\tiurina.ent:                     <- MUST exist (the mod's file)
#           - base\...\q105_yakuza_customer_female.ent   <- MUST exist (the target)
#       link:
#         ...\ebb\pubic_2.mesh:                     <- MUST exist (real resource)
#           - ...\angel\pubic_2.mesh                <- MUST **NOT** exist: ArchiveXL
#                                                      SYNTHESISES this alias
#
# A `link:` value naming a file nobody ships is not a fault, it is the feature.
# So a scan that ignores structure cannot tell the single real defect on this
# install from 519 correct declarations by the same mod.
#
# The "Patch resource X doesn't exist" line in ArchiveXL's log fires on the
# patch block's KEY, which is how the two sides above were pinned down.
#
# Tabs are handled by expanding them rather than by parsing YAML strictly.
# ArchiveXL uses yaml-cpp, which accepts things stricter parsers reject: three
# `.xl` files here contain TAB characters and are refused by PyYAML while
# ArchiveXL loads them happily (2,587 "Applying changes from INCF.xl" lines in
# its log). Reporting those as broken, and then "repairing" a 2,787-line
# world-edit file that already works, is how you cause a regression instead of
# finding one.
#
# ONLY BLOCKS WHOSE SEMANTICS ARE VERIFIED ARE JUDGED. Everything else is
# counted and set aside, because a path this tool does not understand is not
# evidence of anything.
#
# WHAT IT DOES NOT CLAIM
#
# A dangling reference is a dropped declaration, not a crash. Say "this part of
# the mod is inert" and stop there. And note the inverse of the UV HQ Arms
# regression: an inert declaration is harmless precisely BECAUSE it is inert -
# installing the missing dependency wakes it up, and a woken patch competes with
# whatever else touches that resource. Check for collisions before treating a
# dangling reference as something to go and fix.

[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $GameRoot,

    # Defaults to <GameRoot>\archive\pc\mod.
    [string] $ModDir,

    # Also list the resolved references, grouped by where they were found.
    [switch] $All,

    [string] $Json
)

# --- upstream guard ---------------------------------------------------------
# Advisory, and only that: silent while this copy matches what shipped, one
# short line when it does not, and it never blocks or changes an exit code.
# Rationale, and why it is deliberately not a PreToolUse hook: UpstreamGuard.ps1.
$cwGuard = Join-Path $PSScriptRoot '..\..\cyberwise\tools\UpstreamGuard.ps1'
if (Test-Path -LiteralPath $cwGuard) { try { . $cwGuard; Invoke-CwStartupGuard } catch { } }


$ErrorActionPreference = 'Stop'

if (-not $ModDir) { $ModDir = Join-Path $GameRoot 'archive\pc\mod' }
if (-not (Test-Path -LiteralPath $ModDir)) { throw "No archive folder at $ModDir" }

. (Join-Path $PSScriptRoot 'Resolve-ResourcePath.ps1')

# Reuse the archive index reader rather than a second copy of the RDAR parsing.
$repair = Join-Path $PSScriptRoot 'Repair-LoadOrder.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($repair, [ref]$null, [ref]$null)
foreach ($f in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    if ($f.Name -match 'Get-ArchiveHashes|Read-') { Invoke-Expression $f.Extent.Text }
}

# Engine resource extensions worth checking. Deliberately NOT exhaustive: these
# are the kinds an .xl actually names, and adding speculative ones only widens
# the false-positive surface.
$EXT = 'streamingsector|streamingblock|questphase|quest|journal|scene|ent|app|mesh|morphtarget|xbm|mlsetup|mltemplate|anims|animgraph|inkatlas|inkwidget|inkstyle|json|csv|yaml|opusinfo|es|effect|physicalscene|workspot|rig|curveset'
$pathRx = [regex]("(?<p>[A-Za-z0-9_\-.]+(?:[\\/][A-Za-z0-9_\-.]+)+\.(?:$EXT))")

Write-Host ''
Write-Host 'Resource references' -ForegroundColor Cyan

# ------------------------------------------------------- collect references --

$xl = @(Get-ChildItem -LiteralPath $ModDir -Filter '*.xl' -Recurse -File -ErrorAction SilentlyContinue)
if (-not $xl) { Write-Host '  no .xl files'; exit 0 }

$refs    = @{}       # normalised path -> list of .xl files naming it  (JUDGED)
$skipped = 0         # paths in blocks whose semantics we do not verify

foreach ($f in $xl) {
    $block = ''      # current sub-block under resource:  (patch / link / scope)
    $inRes = $false  # inside the top-level resource: mapping
    $resIndent = 0

    foreach ($raw in [System.IO.File]::ReadLines($f.FullName)) {
        # Expand tabs rather than rejecting them - see the header.
        $line = $raw -replace "`t", '    '
        if ($line -match '^\s*#') { continue }
        if (-not $line.Trim())    { continue }

        $indent = $line.Length - $line.TrimStart().Length
        $t = $line.Trim()

        # top-level key resets the section
        if ($indent -eq 0) {
            $inRes = ($t -match '^resource\s*:')
            $block = ''
            $resIndent = 0
            continue
        }
        if ($inRes -and $t -match '^(patch|link|scope|customize)\s*:\s*$') {
            $block = $Matches[1]
            $resIndent = $indent
            continue
        }

        $m = $pathRx.Match($t)
        if (-not $m.Success) { continue }
        $p = $m.Groups['p'].Value.Replace('/', '\').ToLower().Trim()
        if ($p -notmatch '\\') { continue }
        if ($p -match '\.(archive|xl)$') { continue }

        $isValue = $t.StartsWith('-')

        # Judge KEYS ONLY, in both blocks. The values are not defects when they
        # are missing, and for opposite reasons in each block:
        #
        #   patch: values are OPTIONAL COMPATIBILITY TARGETS. A texture mod
        #     lists every body variant it supports - vanilla, HYST, CET tweaks,
        #     burgundeltraut - and whichever you have gets patched. The ones you
        #     do not have are not patched, which is the entire design. ArchiveXL
        #     does not log them, and reporting them told the user that six
        #     working mods were broken.
        #
        #   link: values are aliases ArchiveXL SYNTHESISES. They must not exist.
        #
        # A missing KEY is different in both: it is the mod's own file, the
        # thing it ships and cannot work without. That is the one ArchiveXL
        # itself reports ("Patch resource X doesn't exist"), and the one worth
        # a person's attention.
        $judge = ($inRes -and $block -in @('patch', 'link') -and -not $isValue)

        if (-not $judge) { $skipped++; continue }

        if (-not $refs.ContainsKey($p)) { $refs[$p] = @() }
        if ($refs[$p] -notcontains $f.Name) { $refs[$p] += $f.Name }
    }
}
Write-Host ("  {0} .xl file(s), {1} path(s) judged, {2} set aside (link aliases and unverified blocks)" -f
    $xl.Count, $refs.Count, $skipped)

# ------------------------------------------------- what the archives provide --

$provided = @{}
$archives = @(Get-ChildItem -LiteralPath $ModDir -Filter '*.archive' -File -ErrorAction SilentlyContinue)
foreach ($a in $archives) {
    foreach ($h in (Get-ArchiveHashes -Path $a.FullName)) { $provided[$h] = $a.Name }
}
Write-Host ("  {0} archive(s) providing {1} distinct resource(s)" -f $archives.Count, $provided.Count)

# ------------------------------------------------------------- adjudicate --

$rows = @()
foreach ($p in $refs.Keys) {
    $hash = Get-ResourceHash $p
    # Shipped, not merely named: Resolve-ResourceHash answers for cut content too.
    $ships     = Test-ResourceShipped $hash
    $inVanilla = ($ships -eq $true)
    $inArchive = $provided.ContainsKey($hash)
    $rows += [pscustomobject]@{
        Path     = $p
        Hash     = $hash
        Source   = if ($inVanilla) { 'base game' } elseif ($inArchive) { "archive: $($provided[$hash])" } elseif ($ships -eq $false) { 'MISSING (a game path the game does not ship)' } else { 'MISSING' }
        Dangling = (-not $inVanilla -and -not $inArchive)
        NamedBy  = $refs[$p]
    }
}

$dangling = @($rows | Where-Object Dangling | Sort-Object { $_.NamedBy[0] }, Path)

Write-Host ("  {0} resolved, {1} DANGLING" -f ($rows.Count - $dangling.Count), $dangling.Count)
Write-Host ''

if (-not $dangling) {
    Write-Host '  every path named by an .xl exists' -ForegroundColor Green
} else {
    # Group by the .xl that names them: a missing dependency shows up as one
    # file with several dead paths, which reads as one problem rather than five.
    foreach ($g in ($dangling | Group-Object { $_.NamedBy -join ', ' } | Sort-Object { -$_.Count })) {
        Write-Host ("[{0} dead] {1}" -f $g.Count, $g.Name) -ForegroundColor Red
        foreach ($r in $g.Group) { Write-Host ("    {0}" -f $r.Path) -ForegroundColor DarkRed }
        Write-Host ''
    }
    Write-Host '  A dangling path is a DROPPED declaration, not a crash. The usual cause is' -ForegroundColor DarkGray
    Write-Host '  a dependency that is not installed - the mod works apart from that part.' -ForegroundColor DarkGray
}

if ($All) {
    Write-Host ''
    foreach ($g in ($rows | Where-Object { -not $_.Dangling } | Group-Object Source | Sort-Object { -$_.Count })) {
        Write-Host ("  {0,6}  {1}" -f $g.Count, $g.Name) -ForegroundColor DarkGray
    }
}

if ($Json) {
    # No BOM: Set-Content -Encoding UTF8 writes one under Windows PowerShell 5.1
    # and not under 7, and ConvertFrom-Json on 5.1 reads a BOM'd file as empty.
    [System.IO.File]::WriteAllText($Json, (($rows | ConvertTo-Json -Depth 6) + "`n"),
        (New-Object System.Text.UTF8Encoding($false)))
    Write-Host ("wrote {0}" -f $Json) -ForegroundColor Green
}

if ($dangling.Count) { exit 1 }
exit 0
