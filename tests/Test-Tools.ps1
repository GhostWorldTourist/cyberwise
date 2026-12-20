# Test-Tools.ps1 -- behaviour tests for the shipped tools, against fixtures.
#
#     .\tests\Test-Tools.ps1
#
# WHAT THIS IS FOR
#
# Test-Family.ps1 checks that the family is filed correctly and that every .ps1
# parses. Parsing is not working. Every defect these tools have actually shipped
# was a live-data bug that parsed perfectly:
#
#   - '#' treated as a comment marker in modlist.txt, which silently discarded 61
#     real entries and reported all 61 as "on disk but unlisted" - a fabricated
#     load-order fault, reported to a user twice before it was caught
#   - an LZ4 match copied with a block move instead of byte-at-a-time, which
#     breaks the overlapping runs LZ4 uses to encode repeats
#   - redaction that stopped covering a field, in a report designed to be pasted
#     in public
#
# So these tests build synthetic installs and run the real scripts against them.
# No game, no hardware assumptions, no network. Fixtures are per-test and torn
# down; nothing is written outside the temp directory.
#
# THE NO-NETWORK RULE IS LOAD-BEARING. New-ModManifest picks up a Nexus key from
# Credential Manager on its own, so the manifest fixture MUST pass -NoNexus - the
# first run of it fetched real descriptions for six invented mod ids off the live
# API. A test suite that calls somebody else's server is not a test suite.

[CmdletBinding()]
param(
    [string] $Root,

    # Skip the headless-browser checks. They are the slow part by a wide margin,
    # and Test-ToolMutations.ps1 runs this whole suite nine times over - so it
    # passes -Quick, being a harness for mutations that cannot reach page fit.
    # Never pass it for a real run.
    [switch] $Quick
)

# $PSScriptRoot is EMPTY inside a param default on Windows PowerShell 5.1
# when the script is run with -File or dot-sourced - it is only populated
# under the call operator, and pwsh 7 populates it in every case. So the
# default below is resolved HERE, where it is correct on both engines and
# by every invocation route. See cyberwise/references/environment.md.

if (-not $Root) { $Root = (Split-Path -Parent $PSScriptRoot) }

# EVERY TOOL RUNS THE UPSTREAM GUARD AT STARTUP, and it prints a line when the
# tree differs from the shipped manifest. Test-ToolMutations.ps1 deliberately
# edits shipped tools, so leaving the guard on would prepend an advisory to every
# captured console assertion under the mutation harness - real output, in the
# wrong place, failing tests for a reason that has nothing to do with them.
#
# It is switched OFF here for determinism and switched back ON, against a
# synthetic family in the sandbox, by the guard's own tests at the bottom. Those
# are the only place its output is asserted on.
$env:CYBERWISE_NO_GUARD = '1'

$script:pass = 0
$script:fail = 0
function Ok  { param($m) $script:pass++; Write-Host "ok    $m" -ForegroundColor DarkGreen }
function Bad { param($m, $d) $script:fail++; Write-Host "FAIL  $m" -ForegroundColor Red; if ($d) { $d -split "`n" | ForEach-Object { Write-Host "        $_" -ForegroundColor DarkRed } } }
function Skip { param($m, $why) Write-Host "skip  $m" -ForegroundColor Yellow; Write-Host "        $why" -ForegroundColor DarkYellow }

$tools = @{
    Profile = Join-Path $Root 'skills\cyberwise-reports\tools\New-SystemProfile.ps1'
    PageFit = Join-Path $Root 'skills\cyberwise-reports\tools\Measure-PageFit.ps1'
    Preset  = Join-Path $Root 'skills\cyberwise-saves\tools\Decode-Preset.ps1'
    Save    = Join-Path $Root 'skills\cyberwise-saves\tools\Expand-Save.ps1'
}

$sandbox = Join-Path ([IO.Path]::GetTempPath()) ("cw-tools-" + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Path $sandbox -Force | Out-Null

# A game root the tools will accept. They gate on the exe existing, so a stub is
# enough - none of the load-order logic reads it.
function New-FixtureGame {
    param([string]$Name, [string[]]$Archives, [string[]]$ModlistLines, [switch]$NoModlist)
    $g = Join-Path $sandbox $Name
    $mod = Join-Path $g 'archive\pc\mod'
    New-Item -ItemType Directory -Path $mod -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $g 'bin\x64') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $g 'bin\x64\Cyberpunk2077.exe') 'stub' -NoNewline
    foreach ($a in $Archives) { Set-Content -LiteralPath (Join-Path $mod $a) 'x' -NoNewline }
    if (-not $NoModlist) { Set-Content -LiteralPath (Join-Path $mod 'modlist.txt') (($ModlistLines -join "`n") + "`n") -NoNewline }
    return $g
}

function Get-Profile {
    param([string]$GameRoot, [switch]$NoRedact, [switch]$WithHtml)
    $id   = [guid]::NewGuid().ToString('N').Substring(0,6)
    $md   = Join-Path $sandbox "profile-$id.md"
    $html = Join-Path $sandbox "profile-$id.html"
    $splat = @{ GameRoot = $GameRoot; Md = $md }
    if ($WithHtml) { $splat.Html = $html } else { $splat.NoHtml = $true }
    if ($NoRedact) { $splat.NoRedact = $true }
    & $tools.Profile @splat *>$null
    if ($WithHtml) { return (Get-Content -LiteralPath $html -Raw) }
    return (Get-Content -LiteralPath $md -Raw)
}

# Write-Host writes to the INFORMATION stream, not stdout. Capturing a tool's
# console report needs 6>&1; without it every assertion below runs against an
# empty string and passes or fails for the wrong reason.
function Get-Console {
    param([scriptblock]$Call)
    return (& $Call 6>&1 2>&1 | Out-String)
}

# Write-Warning is stream 3, which Get-Console does not take. The Discord cap is
# reported as a warning, so those tests need everything the tool emits.
function Get-AllOutput {
    param([scriptblock]$Call)
    return (& $Call *>&1 | Out-String)
}

Write-Host "tool fixtures under $sandbox`n"

# ============================================================ load order =====
#
# The regression that matters most. '#' and '!' are legitimate LEADING
# characters in archive filenames - mods use them to sort early - so a parser
# that strips '^#' as comments drops real entries and then reports them as
# missing from the very list they are in.

$g = New-FixtureGame -Name 'hash-in-modlist' `
    -Archives @('#ZZZ_first.archive', '!bang.archive', 'normal.archive', 'orphan.archive') `
    -ModlistLines @('#ZZZ_first.archive', '!bang.archive', 'normal.archive', 'gone.archive')

$rep = Get-Profile -GameRoot $g

# 4 entries proves nothing was stripped; 3 would mean '#' was eaten as a comment.
if ($rep -match 'modlist\.txt - (\d+) entries, (\d+) unlisted, (\d+) missing') {
    $entries, $unlisted, $missing = [int]$matches[1], [int]$matches[2], [int]$matches[3]
    $problems = @(
        if ($entries -ne 4)  { "counted $entries modlist entries, expected 4 - a '#' line was probably stripped as a comment" }
        # orphan.archive only. If '#' were stripped, #ZZZ_first would join it.
        if ($unlisted -ne 1) { "reported $unlisted unlisted, expected exactly 1 (orphan.archive)" }
        if ($missing -ne 1)  { "reported $missing missing, expected exactly 1 (gone.archive)" }
    )
    if ($problems) { Bad "modlist.txt: '#' is a filename character, not a comment" ($problems -join "`n") }
    else           { Ok  "modlist.txt: '#'- and '!'-led entries count as listed" }
} else {
    Bad "modlist.txt: '#' is a filename character, not a comment" 'the report has no load-order summary line at all'
}

# The counters above could both be right by accident if the tool simply never
# reports anything. Prove the detector fires when there IS something to find.
if ($rep -match 'archive\(s\) on disk but absent from modlist\.txt') {
    Ok 'an genuinely unlisted archive is still flagged'
} else {
    Bad 'an genuinely unlisted archive is still flagged' 'orphan.archive was on disk and not in the list, but nothing was raised'
}

# ...and that it stays quiet when there is not. A check that always fires is as
# useless as one that never does.
$clean = New-FixtureGame -Name 'clean-modlist' `
    -Archives @('#early.archive', 'b.archive') -ModlistLines @('#early.archive', 'b.archive')
$cleanRep = Get-Profile -GameRoot $clean
if ($cleanRep -match 'on disk but absent from modlist') {
    Bad 'a fully-listed install raises no unlisted flag' "flagged something on an install where every archive is listed - almost certainly the '#' bug"
} else {
    Ok 'a fully-listed install raises no unlisted flag'
}

$none = New-FixtureGame -Name 'no-modlist' -Archives @('a.archive') -NoModlist
$noneRep = Get-Profile -GameRoot $none
if ($noneRep -match 'No modlist\.txt' -or $noneRep -match 'no modlist\.txt \(alphabetical\)') {
    Ok 'a missing modlist.txt is reported as alphabetical fallback'
} else {
    Bad 'a missing modlist.txt is reported as alphabetical fallback' 'no mention of the fallback in the report'
}

# ============================================================== redaction ====
#
# The markdown output exists to be pasted into Discord. Redaction is on by
# default; a field that quietly stops being covered leaks a real username.

$redacted = Get-Profile -GameRoot $g
$leaks = @(
    if ($redacted -match [regex]::Escape($env:USERNAME)) { "the Windows username appears in the redacted report" }
    if ($redacted -match [regex]::Escape($sandbox))      { "the full fixture path appears in the redacted report" }
    if ($redacted -match 'C:\\Users\\')                  { "a C:\Users\ path appears in the redacted report" }
)
if ($leaks) { Bad 'the markdown carries no path or machine identity' ($leaks -join "`n") }
else        { Ok  'the markdown carries no path or machine identity' }

# The install path reaches the HTML footer only - the markdown never carries it
# at all. Redaction is therefore an HTML-side property, and this is where a
# regression would actually leak.
$htmlRed = Get-Profile -GameRoot $g -WithHtml
$htmlLeaks = @(
    if ($htmlRed -match [regex]::Escape($env:USERPROFILE)) { 'the user profile path is in the HTML footer' }
    if ($htmlRed -match "(?i)\\$([regex]::Escape($env:USERNAME))\b") { 'the Windows username is in the HTML footer' }
)
if ($htmlLeaks) { Bad 'the HTML footer redacts the install path by default' ($htmlLeaks -join "`n") }
else            { Ok  'the HTML footer redacts the install path by default' }

# And -NoRedact must actually turn it off, or the switch is a lie. Fixtures live
# under the temp dir, so the un-redacted footer should show that real path.
$htmlPlain = Get-Profile -GameRoot $g -WithHtml -NoRedact
if ($htmlPlain -match [regex]::Escape((Split-Path -Leaf $g))) { Ok 'the -NoRedact switch restores the real path' }
else { Bad 'the -NoRedact switch restores the real path' 'the path was still redacted with -NoRedact' }

# ============================================================ discord cap ====
#
# The markdown exists to be pasted into a help channel, and Discord does not
# truncate an over-long message - it REFUSES it. So a report that quietly runs
# past 2000 characters is one the user cannot send at all, and finds that out
# while already stuck. The tool has to say so itself.
#
# A profile only runs long when a flag carries a lot of items, so the fixture is
# an install whose archives and modlist entries all have long names.
$capNames = 1..8 | ForEach-Object { "unlisted-$_-" + ('x' * 100) + '.archive' }
$capGone  = 1..8 | ForEach-Object { "missing-$_-"  + ('x' * 100) + '.archive' }
$capGame  = New-FixtureGame -Name 'discord-cap' -Archives $capNames -ModlistLines $capGone
$capMd    = Join-Path $sandbox 'cap.md'
$capOut   = Get-AllOutput { & $tools.Profile -GameRoot $capGame -Md $capMd -NoHtml }
$capChars = (Get-Content -LiteralPath $capMd -Raw).Length

if ($capChars -le 2000) {
    Bad 'the markdown warns when it is too long to paste' `
        "the fixture only produced $capChars characters, so the warning was never reachable - the test proves nothing"
} elseif ($capOut -match '2000') {
    Ok 'the markdown warns when it is too long to paste'
} else {
    Bad 'the markdown warns when it is too long to paste' `
        "$capChars characters written and nothing said about the cap:`n$capOut"
}

# And it must stay quiet on a report that fits, or the warning is noise people
# learn to scroll past. The clean fixture raises no flags at all, so its markdown
# is the smallest this tool ever writes.
$smallMd  = Join-Path $sandbox 'small.md'
$smallOut = Get-AllOutput { & $tools.Profile -GameRoot $clean -Md $smallMd -NoHtml }
$smallChars = (Get-Content -LiteralPath $smallMd -Raw).Length
if ($smallChars -gt 2000) {
    Skip 'a pasteable markdown says nothing about the cap' "even the minimal report is $smallChars characters"
} elseif ($smallOut -match '2000') {
    Bad 'a pasteable markdown says nothing about the cap' "warned about the cap on a $smallChars-character report"
} else {
    Ok 'a pasteable markdown says nothing about the cap'
}

# ================================================================== LZ4 ======
#
# Expand-Save carries a hand-rolled LZ4 BLOCK decoder because .NET has none. The
# subtle part is that a match must be copied ONE BYTE AT A TIME: LZ4 encodes
# repeats as a match that overlaps its own output, so a block move produces
# zeroes or stale bytes where the repeat should be.

function New-Lz4Save {
    param([byte[]]$Block, [int]$DecompressedSize, [string]$Path)
    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)
    $bw.Write([byte[]][char[]]'VASC')          # magic, stored reversed
    $bw.Write([uint32]193)                     # saveVersion
    $bw.Write([uint32]13)                      # gameVersion
    $bw.Write([byte[]](,0 * 13))               # 13 misc bytes
    $bw.Write([byte[]][char[]]'FZLC')          # chunk table marker (scanned for)
    $bw.Write([uint32]1)                       # chunkCount
    $payloadAt = 25 + 8 + 12                   # header+marker+count, then one triplet
    $bw.Write([uint32]$payloadAt)              # fileOffset
    $bw.Write([uint32]($Block.Length + 8))     # compressedSize, incl. 8-byte chunk header
    $bw.Write([uint32]$DecompressedSize)       # decompressedSize
    $bw.Write([byte[]][char[]]'XNLZ')          # chunk header
    $bw.Write([uint32]$DecompressedSize)
    $bw.Write($Block)
    $bw.Flush()
    [IO.File]::WriteAllBytes($Path, $ms.ToArray())
    $bw.Dispose(); $ms.Dispose()
}

# token 0x22: literal length 2, match length 2+4=6. Literals "ab", then a match
# at offset 2 - which reads bytes the match itself is writing. Correct output is
# "abababab"; a block-move decoder gives "ab" followed by six wrong bytes.
$overlap = [byte[]]@(0x22, 0x61, 0x62, 0x02, 0x00)
$savePath = Join-Path $sandbox 'overlap.dat'
$outPath  = Join-Path $sandbox 'overlap.bin'
New-Lz4Save -Block $overlap -DecompressedSize 8 -Path $savePath
& $tools.Save -SavePath $savePath -OutPath $outPath *>$null
$got = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($outPath))
if ($got -eq 'abababab') { Ok 'LZ4: an overlapping match decodes as a repeat' }
else { Bad 'LZ4: an overlapping match decodes as a repeat' "got '$got', expected 'abababab' - the match copy is not byte-at-a-time" }

# Literals-only, the other end of the token encoding: high nibble 5, low nibble 0.
$literal = [byte[]]@(0x50, 0x68, 0x65, 0x6C, 0x6C, 0x6F)   # "hello"
$savePath2 = Join-Path $sandbox 'literal.dat'
$outPath2  = Join-Path $sandbox 'literal.bin'
New-Lz4Save -Block $literal -DecompressedSize 5 -Path $savePath2
& $tools.Save -SavePath $savePath2 -OutPath $outPath2 *>$null
$got2 = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($outPath2))
if ($got2 -eq 'hello') { Ok 'LZ4: a literals-only block decodes' }
else { Bad 'LZ4: a literals-only block decodes' "got '$got2', expected 'hello'" }

# ============================================================ ACU presets ====
#
# A preset key is an FNV1a-64 hash of the customization GROUP name, not a
# localization key. The rule that matters: an unrecognised hash must be PRINTED,
# never dropped, or a preset silently reports as smaller than it is.

$presetDir = Join-Path $sandbox 'presets'
New-Item -ItemType Directory -Path $presetDir -Force | Out-Null
$csv = Join-Path $Root 'skills\cyberwise-saves\tools\preset-groups.csv'
$map = @{}; Import-Csv $csv | ForEach-Object { $map[$_.Group] = $_.Hash }

$hairHash = $map['hairstyle']
$bogus    = '1234567890123456789'
Set-Content -LiteralPath (Join-Path $presetDir 'Nomad alpha.preset') "LocKey#${hairHash}:12`nLocKey#${bogus}:3`n"
Set-Content -LiteralPath (Join-Path $presetDir 'Nomad beta.preset')  "LocKey#${hairHash}:29`n"

$one = Get-Console { & $tools.Preset -Path (Join-Path $presetDir 'Nomad alpha.preset') -GroupCsv $csv }
$problems = @(
    if ($one -notmatch 'Hairstyle')      { 'a known group did not resolve to its label' }
    if ($one -notmatch [regex]::Escape("?$bogus")) { 'an unknown hash was dropped instead of printed as ?<hash>' }
    if ($one -notmatch '\b12\b')         { 'the slider index was lost' }
)
if ($problems) { Bad 'presets: known groups resolve and unknown hashes survive' ($problems -join "`n") }
else           { Ok  'presets: known groups resolve and unknown hashes survive' }

# The compare table strips the prefix every preset name shares, so the character
# name does not eat the column width. It must derive that prefix, not assume one.
$cmp = Get-Console { & $tools.Preset -Directory $presetDir -Compare -GroupCsv $csv }
if ($cmp -match '\balpha\b' -and $cmp -match '\bbeta\b' -and $cmp -notmatch 'Nomad\s+alpha') {
    Ok 'presets: the shared name prefix is derived and stripped'
} else {
    Bad 'presets: the shared name prefix is derived and stripped' "expected bare 'alpha'/'beta' columns`n$cmp"
}

# A shared prefix that is not a whole word must be left alone - trimming "Val"
# off "Jackie"/"Jackson" would mangle both names.
$midWord = Join-Path $sandbox 'midword'
New-Item -ItemType Directory -Path $midWord -Force | Out-Null
Set-Content -LiteralPath (Join-Path $midWord 'Jackie.preset') "LocKey#${hairHash}:1`n"
Set-Content -LiteralPath (Join-Path $midWord 'Jackson.preset')  "LocKey#${hairHash}:2`n"
$mw = Get-Console { & $tools.Preset -Directory $midWord -Compare -GroupCsv $csv }
if ($mw -match 'Jackie' -and $mw -match 'Jackson') {
    Ok 'presets: a mid-word shared prefix is left intact'
} else {
    Bad 'presets: a mid-word shared prefix is left intact' "names were trimmed at a non-word boundary`n$mw"
}

# ================================================================= backups ===
#
# The undo gap. Nothing in this family modifies a user's install, but an
# assistant following it will - modlist.txt, another author's .yaml, user.ini -
# and those edits have no undo. These tests exist because the FIRST version of
# Show-ModFileDiff reported "3 lines removed, 0 added" for a one-line insertion:
# `(if (...) {...} else {...})` is not a valid sub-expression in PowerShell, so
# the new text came back empty. The write was correct; only the PREVIEW lied.
#
# A preview that lies is worse than no preview, because it is the thing the user
# is being asked to approve.

. (Join-Path $Root 'skills\cyberwise\tools\ModFileBackup.ps1')

$vault = Join-Path $sandbox 'vault'
$mf    = Join-Path $sandbox 'modlist.txt'
$orig  = "#early.archive`nb.archive`nc.archive"
Set-Content -LiteralPath $mf -Value $orig -NoNewline

# --- the diff must be arithmetically true ---------------------------------
$d = Show-ModFileDiff -Path $mf -NewText "#early.archive`nb.archive`nZZZ.archive`nc.archive" 6>$null
$problems = @(
    if (-not $d.Changed)   { 'an inserted line was reported as no change' }
    if ($d.Added   -ne 1)  { "reported $($d.Added) lines added, expected 1" }
    if ($d.Removed -ne 0)  { "reported $($d.Removed) lines removed, expected 0 - the preview is lying about the edit" }
)
if ($problems) { Bad 'backups: the diff counts the actual change' ($problems -join "`n") }
else           { Ok  'backups: the diff counts the actual change' }

# A preview must not touch the file.
if ((Get-Content -LiteralPath $mf -Raw) -eq $orig) { Ok 'backups: a preview writes nothing' }
else { Bad 'backups: a preview writes nothing' 'Show-ModFileDiff modified the file' }

# An identical write is not a change, and must not burn a snapshot.
$same = Show-ModFileDiff -Path $mf -NewText $orig 6>$null
if (-not $same.Changed) { Ok 'backups: an identical write reports no change' }
else { Bad 'backups: an identical write reports no change' 'a no-op edit was reported as a change' }

# --- write, then undo ------------------------------------------------------
$updated = "#early.archive`nb.archive`nZZZ.archive`nc.archive"
$snap = Set-ModFileContent -Path $mf -NewText $updated -Note 'test' -Vault $vault -Confirm:$false 6>$null
if ((Get-Content -LiteralPath $mf -Raw) -eq $updated) { Ok 'backups: the safe write actually writes' }
else { Bad 'backups: the safe write actually writes' 'the file was not updated' }

Restore-ModFile -Path $mf -Vault $vault -Confirm:$false 6>$null | Out-Null
if ((Get-Content -LiteralPath $mf -Raw) -eq $orig) { Ok 'backups: restore returns the original bytes' }
else { Bad 'backups: restore returns the original bytes' "got: $(Get-Content -LiteralPath $mf -Raw)" }

# Restoring must itself be undoable, or picking the wrong snapshot is a dead end.
if ((Get-ModFileBackup -Path $mf -Vault $vault).Count -ge 2) {
    Ok 'backups: a restore snapshots the state it replaced'
} else {
    Bad 'backups: a restore snapshots the state it replaced' 'restore left no way back to the pre-restore contents'
}

# --- the vault must not live in the install --------------------------------
# A manager purge or redeploy owns the game tree and will take the backups with
# it. Default vault must be outside it.
$defaultVault = Get-ModBackupVault
if ($defaultVault -like "*$([IO.Path]::DirectorySeparatorChar)Cyberpunk 2077*") {
    Bad 'backups: the default vault is outside the game directory' "vault resolves to $defaultVault"
} elseif ($defaultVault -like "$env:LOCALAPPDATA*") {
    Ok 'backups: the default vault is outside the game directory'
} else {
    Bad 'backups: the default vault is outside the game directory' "unexpected vault location: $defaultVault"
}

# --- refuse to swallow an archive ------------------------------------------
$big = Join-Path $sandbox 'huge.archive'
$fs = [IO.File]::Create($big); $fs.SetLength(60MB); $fs.Close()
$threw = $false
try { Backup-ModFile -Path $big -Vault $vault -ErrorAction Stop | Out-Null } catch { $threw = $true }
if ($threw) { Ok 'backups: an oversized file is refused without -Force' }
else { Bad 'backups: an oversized file is refused without -Force' 'a 60 MB file was copied into the vault silently' }
Remove-Item -LiteralPath $big -Force

# ============================================================ snapshots ======
#
# The diff has to catch a LOAD ORDER move: the file is byte-identical, its
# timestamp is unchanged, and only its position in modlist.txt differs - so it
# now wins or loses files it did not before, with no evidence anywhere on disk.
# That is the change this tool exists for, and the one a hash-based approach
# misses entirely.

$snapTool = Join-Path $Root 'skills\cyberwise-crashes\tools\New-InstallSnapshot.ps1'
$cmpTool  = Join-Path $Root 'skills\cyberwise-crashes\tools\Compare-InstallSnapshot.ps1'

$snapGame = New-FixtureGame -Name 'snapgame' `
    -Archives @('a.archive','b.archive','c.archive') `
    -ModlistLines @('a.archive','b.archive','c.archive')

# Snapshots go to a real user path, so redirect to the sandbox for the test.
$snapHome = Join-Path $sandbox 'snaphome'
New-Item -ItemType Directory -Path (Join-Path $snapHome 'Saved Games\CD Projekt Red\Cyberpunk 2077\Cyberwise\snapshots') -Force | Out-Null
$realProfile = $env:USERPROFILE
try {
    $env:USERPROFILE = $snapHome

    Get-Console { & $snapTool -GameRoot $snapGame -Label 'one' } | Out-Null
    Start-Sleep -Seconds 1     # snapshot names are per-second; two in one second collide

    # Reorder ONLY - no file on disk changes at all.
    Set-Content -LiteralPath (Join-Path $snapGame 'archive\pc\mod\modlist.txt') `
        "c.archive`na.archive`nb.archive`n" -NoNewline
    Get-Console { & $snapTool -GameRoot $snapGame -Label 'two' } | Out-Null

    $diff = Get-Console { & $cmpTool }
    $problems = @(
        if ($diff -notmatch 'LOAD ORDER')  { 'a pure reorder was not reported' }
        if ($diff -notmatch 'c\.archive')  { 'the moved entry was not named' }
        if ($diff -match 'ARCHIVE \+')     { 'reported an added archive when none was added' }
        if ($diff -match 'ARCHIVE -')      { 'reported a removed archive when none was removed' }
    )
    if ($problems) { Bad 'snapshots: a load-order move is detected with no file change' ($problems -join "`n") }
    else           { Ok  'snapshots: a load-order move is detected with no file change' }

    # A genuinely added mod must show up too.
    Start-Sleep -Seconds 1
    Set-Content -LiteralPath (Join-Path $snapGame 'archive\pc\mod\d.archive') 'x' -NoNewline
    Get-Console { & $snapTool -GameRoot $snapGame -Label 'three' } | Out-Null
    $diff2 = Get-Console { & $cmpTool }
    if ($diff2 -match 'ARCHIVE \+' -and $diff2 -match 'd\.archive') { Ok 'snapshots: an added archive is reported' }
    else { Bad 'snapshots: an added archive is reported' "no addition reported:`n$diff2" }

    # And no change must report no change, or the tool cries wolf.
    Start-Sleep -Seconds 1
    Get-Console { & $snapTool -GameRoot $snapGame -Label 'four' } | Out-Null
    $diff3 = Get-Console { & $cmpTool }
    if ($diff3 -match 'Nothing changed') { Ok 'snapshots: an unchanged install reports no change' }
    else { Bad 'snapshots: an unchanged install reports no change' "reported changes on an untouched install:`n$diff3" }
}
finally { $env:USERPROFILE = $realProfile }

# ========================================================== patch watch ======
#
# The sweep that makes overriding another author's file safe. Without it, an
# override silently keeps winning over every fix they ship afterwards - the one
# failure mode that made overriding a whole file a bad idea in the first place.

. (Join-Path $Root 'skills\cyberwise\tools\ModPatchWatch.ps1')

$pwDir = Join-Path $sandbox 'patchwatch'
New-Item -ItemType Directory -Path $pwDir -Force | Out-Null
$script:PatchStore = Join-Path $pwDir 'patches.json'   # never touch the real store

$upstream = Join-Path $pwDir 'their.yaml'
$override = Join-Path $pwDir 'mine.yaml'
Set-Content -LiteralPath $upstream 'author: v1' -NoNewline
Set-Content -LiteralPath $override 'mine: v1'   -NoNewline

Register-ModPatch -Name 'T' -UpstreamPath $upstream -OverridePath $override -Note 'why' 6>$null | Out-Null

$s = (Test-ModPatches -Quiet | Where-Object Name -eq 'T').State
if ($s -eq 'OK') { Ok 'patchwatch: an untouched upstream file reports OK' }
else { Bad 'patchwatch: an untouched upstream file reports OK' "reported $s" }

# The one that matters: the author ships an update.
Set-Content -LiteralPath $upstream 'author: v2 with their own fix' -NoNewline
$s = (Test-ModPatches -Quiet | Where-Object Name -eq 'T').State
if ($s -eq 'CHANGED') { Ok 'patchwatch: an upstream update is detected' }
else { Bad 'patchwatch: an upstream update is detected' "reported $s - a stale override would go unnoticed" }

# Re-registering against the new version clears it, which is the re-derive loop.
Register-ModPatch -Name 'T' -UpstreamPath $upstream -OverridePath $override -Note 'why' 6>$null | Out-Null
$s = (Test-ModPatches -Quiet | Where-Object Name -eq 'T').State
if ($s -eq 'OK') { Ok 'patchwatch: re-registering after re-deriving clears the warning' }
else { Bad 'patchwatch: re-registering after re-deriving clears the warning' "reported $s" }

# An override that is not actually installed protects nothing.
Remove-Item -LiteralPath $override -Force
$s = (Test-ModPatches -Quiet | Where-Object Name -eq 'T').State
if ($s -eq 'NOOVER') { Ok 'patchwatch: a missing override file is reported' }
else { Bad 'patchwatch: a missing override file is reported' "reported $s" }

Remove-Item -LiteralPath $upstream -Force
$s = (Test-ModPatches -Quiet | Where-Object Name -eq 'T').State
if ($s -eq 'GONE') { Ok 'patchwatch: an uninstalled upstream mod is reported' }
else { Bad 'patchwatch: an uninstalled upstream mod is reported' "reported $s" }

# --- the index, and the reconciliation -------------------------------------
# Both exist because of one incident: an override was built, never registered,
# and ten days later had broken the player's arms with nothing able to connect
# the symptom to the intervention. So there are two claims to hold: an override
# on disk that nobody registered gets FOUND, and a registered one can be found
# by what it AFFECTS rather than by its name.

$rcRoot = Join-Path $pwDir 'staging'
New-Item -ItemType Directory -Path (Join-Path $rcRoot 'TheirMod-99\archive\pc\mod') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $rcRoot 'MyFix-1.0\archive\pc\mod')   -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $rcRoot 'MyAddition\r6\tweaks\zzz_x') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $rcRoot 'TheirMod-99\archive\pc\mod\thing.xl') 'author'  -NoNewline
# The author's mod ships more than the file you overrode - the realistic shape.
# Without this the pair is symmetric and neither can be called the override.
Set-Content -LiteralPath (Join-Path $rcRoot 'TheirMod-99\archive\pc\mod\thing.archive') 'data' -NoNewline
Set-Content -LiteralPath (Join-Path $rcRoot 'MyFix-1.0\archive\pc\mod\thing.xl')   'fixed'   -NoNewline
Set-Content -LiteralPath (Join-Path $rcRoot 'MyAddition\r6\tweaks\zzz_x\new.yaml') 'records' -NoNewline

$found = @(Find-UnregisteredOverride -SearchPath $rcRoot)
if ($found.Count -eq 1 -and $found[0].Mod -eq 'MyFix-1.0') {
    Ok 'patchwatch: an override nobody registered is found on disk'
} else {
    Bad 'patchwatch: an override nobody registered is found on disk' "found $($found.Count): $(($found | ForEach-Object Mod) -join ', ')"
}

# A mod that ADDS files is not an override, and flagging it would train people
# to ignore the report - which is worse than not having one.
if (@($found | Where-Object Mod -eq 'MyAddition').Count -eq 0) {
    Ok 'patchwatch: a mod that only adds files is not called an override'
} else {
    Bad 'patchwatch: a mod that only adds files is not called an override' 'additive mod flagged'
}

# Once registered, it must drop out of the report.
Register-ModPatch -Name 'MyFix-1.0' `
    -UpstreamPath (Join-Path $rcRoot 'TheirMod-99\archive\pc\mod\thing.xl') `
    -OverridePath (Join-Path $rcRoot 'MyFix-1.0\archive\pc\mod\thing.xl') -Note 'registered now' 6>$null | Out-Null
if (@(Find-UnregisteredOverride -SearchPath $rcRoot).Count -eq 0) {
    Ok 'patchwatch: registering an override clears it from the reconcile report'
} else {
    Bad 'patchwatch: registering an override clears it from the reconcile report' 'still reported after registration'
}

# Two mods shipping ONLY the same file are symmetric: nothing on disk says which
# is the override. Reporting both is the honest answer; picking one would be a
# guess presented as a finding.
$symRoot = Join-Path $pwDir 'symmetric'
New-Item -ItemType Directory -Path (Join-Path $symRoot 'A-1\archive\pc\mod') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $symRoot 'B-1\archive\pc\mod') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $symRoot 'A-1\archive\pc\mod\same.xl') 'a' -NoNewline
Set-Content -LiteralPath (Join-Path $symRoot 'B-1\archive\pc\mod\same.xl') 'b' -NoNewline
$sym = @(Find-UnregisteredOverride -SearchPath $symRoot)
if ($sym.Count -eq 2) {
    Ok 'patchwatch: a symmetric pair is reported as a pair, not guessed between'
} else {
    Bad 'patchwatch: a symmetric pair is reported as a pair, not guessed between' "reported $($sym.Count)"
}

# An .xl redirects resources that appear nowhere in its own filename. Indexing
# those targets is the difference between "have we touched arms?" answering and
# not - so the parser has to read them.
$xlPath = Join-Path $pwDir 'targets.xl'
@'
resource:
    patch:
        donor\arms_hq\arm_l.mesh:
            - base\characters\common\player_base_bodies\player_female_average\arms_hq\a0_000_pwa_base_hq__l.mesh
            - base\characters\cyberware\player\a0_005__strongarms\entities\meshes\a0_005_wa__strongarms_l.mesh
'@ | Set-Content -LiteralPath $xlPath
$targets = @(Get-XlPatchTarget $xlPath)
if (@($targets | Where-Object { $_ -match 'strongarms' }).Count -eq 1 -and
    @($targets | Where-Object { $_ -match 'arms_hq' }).Count -ge 2) {
    Ok 'patchwatch: an .xl patch target is indexed, not just the .xl filename'
} else {
    Bad 'patchwatch: an .xl patch target is indexed, not just the .xl filename' "got $($targets.Count): $($targets -join ', ')"
}

Register-ModPatch -Name 'XlEntry' -UpstreamPath $xlPath -OverridePath $xlPath -Note 'x' 6>$null | Out-Null
$hit = @(Test-ModPatches -Affects 'strongarms' -Quiet)
if (@($hit | Where-Object Name -eq 'XlEntry').Count -eq 1) {
    Ok 'patchwatch: -Affects finds an entry by a resource it redirects'
} else {
    Bad 'patchwatch: -Affects finds an entry by a resource it redirects' 'symptom-to-intervention lookup missed it'
}

# @($null).Count is 1, so a naive emptiness test skips exactly the entries that
# need backfilling. This shipped that way for one run and reported 'backfilled 0'
# on a registry where every entry needed it.
$all = @(Get-ModPatch)
foreach ($e in $all) { $e.PSObject.Properties.Remove('Affects') }
Save-ModPatchStore $all
Update-ModPatchAffects 6>$null
$idx = @(Get-ModPatch | Where-Object { @($_.Affects | Where-Object { $_ }).Count })
if ($idx.Count -eq $all.Count) {
    Ok 'patchwatch: backfill fills every entry that has no index'
} else {
    Bad 'patchwatch: backfill fills every entry that has no index' "$($idx.Count) of $($all.Count) indexed"
}

$script:PatchStore = Join-Path $env:LOCALAPPDATA 'cyberwise\patches.json'   # restore

# =============================================================== manifest ====
#
# The manifest reads a manager's staging folder names, and Vortex's convention is
# the only reason tier 1 works without credentials:
#
#     <Display Name>-<NexusID>-<version>-<unix timestamp>
#
# Nothing enforces it. An MO2 folder or a hand-unzipped one simply does not
# match, and the rule that matters is that those still LIST - a mod dropped from
# an inventory is a mod nobody knows they have.

$stage = Join-Path $sandbox 'staging'
function New-StagedMod {
    param([string]$Folder, [string[]]$Files, [string]$Root = $stage)
    foreach ($f in $Files) {
        $full = Join-Path (Join-Path $Root $Folder) $f
        New-Item -ItemType Directory -Path (Split-Path $full) -Force | Out-Null
        Set-Content -LiteralPath $full 'x' -NoNewline
    }
}

# A name with hyphens in it, so the lazy match has to find the RIGHT id.
New-StagedMod 'Cyber-Engine-Tweaks-107-1-35-1-1750000000' @('bin\x64\plugins\cyber_engine_tweaks\mods\foo\init.lua')
# Version segments are not always numeric - "2k" and "1-0-beta" are real.
New-StagedMod 'Preem Textures-777-2k-1750000000'          @('archive\pc\mod\y.archive')
New-StagedMod 'Better Handling-1234-2-1-0-1750000000'     @('archive\pc\mod\x.archive')
# No Vortex convention at all: MO2, or unzipped by hand.
New-StagedMod 'ManuallyUnzippedMod'                       @('r6\scripts\a.reds')
# A genuine ASI, which must not be confused with the CET case above.
New-StagedMod 'RealAsi-42-1-0-1750000000'                 @('bin\x64\plugins\thing.asi')
New-StagedMod 'NothingKnown-66-1-0-1750000000'            @('readme.txt')

$manifestTool = Join-Path $Root 'skills\cyberwise-reports\tools\New-ModManifest.ps1'
$mdOut  = Join-Path $sandbox 'manifest.md'
$htmOut = Join-Path $sandbox 'manifest.html'

# -NoNexus is mandatory here. With a key in Credential Manager the tool would
# reach the live API and fetch real descriptions for these invented ids - slow,
# non-deterministic, and rude to somebody else's server.
$mmConsole = Get-Console {
    & $manifestTool -StagingRoot $stage -Out $mdOut -HtmlOut $htmOut -NoNexus `
        -CachePath (Join-Path $sandbox 'mm-cache.json') -OverridePath (Join-Path $sandbox 'nsfw.json')
}
$mm = Get-Content -LiteralPath $mdOut -Raw

# Sections are '## <kind>  (n)'; split so a mod filed under the wrong one shows.
$sections = @{}
$curKind = $null
foreach ($line in ($mm -split "`r?`n")) {
    if ($line -match '^##\s+(\S+)') { $curKind = $matches[1]; $sections[$curKind] = @(); continue }
    if ($curKind -and $line -match '^\*\*') { $sections[$curKind] += $line }
}

$problems = @(
    if ($mm -notmatch '\*\*6\*\* mods listed') { 'not all six staged folders were listed' }
    # The lazy name match must not stop at the first hyphen.
    if ($mm -notmatch 'Cyber-Engine-Tweaks\]\(https://www\.nexusmods\.com/cyberpunk2077/mods/107\)') {
        'a hyphenated mod name did not resolve to the right Nexus id'
    }
    if ($mm -notmatch 'v2k')     { 'a non-numeric version ("2k") was lost or mangled' }
    if ($mm -notmatch 'v2\.1\.0'){ 'a dashed version (2-1-0) did not become 2.1.0' }
)
if ($problems) { Bad 'manifest: Vortex folder names parse into name, id and version' ($problems -join "`n") }
else           { Ok  'manifest: Vortex folder names parse into name, id and version' }

# The one that matters most: a non-conforming folder must still appear.
if ($mm -match '\*\*ManuallyUnzippedMod\*\*') {
    Ok 'manifest: a folder with no Vortex convention still lists'
} else {
    Bad 'manifest: a folder with no Vortex convention still lists' 'an MO2/hand-unzipped mod was dropped from the inventory entirely'
}

# bin\x64\plugins is an ANCESTOR of the CET mods path, so a naive Test-Path tags
# every CET mod as an ASI plugin as well.
#
# Section headings alone cannot show this: a mod is filed under its PRIMARY
# footprint, and CET wins that ordering either way. The spurious second label
# only surfaces in the meta line, which joins multiple footprints as "CET+ASI".
# Asserting on the section would pass while the bug was present - it did.
$asi = $sections['ASI']
$cet = $sections['CET']
$problems = @(
    if (-not ($cet -match 'Cyber-Engine-Tweaks')) { 'the CET mod was not filed under CET' }
    if ($mm -match 'CET\+ASI')                    { 'the CET mod was ALSO tagged ASI - bin\x64\plugins matched as an ancestor' }
    if (-not ($asi -match 'RealAsi'))             { 'a real .asi plugin was not tagged ASI' }
)
if ($problems) { Bad 'manifest: a CET mod is not mistaken for an ASI plugin' ($problems -join "`n") }
else           { Ok  'manifest: a CET mod is not mistaken for an ASI plugin' }

if ($sections['other'] -match 'NothingKnown') { Ok 'manifest: an unrecognised layout is filed as other, not dropped' }
else { Bad 'manifest: an unrecognised layout is filed as other, not dropped' 'the mod with no known deploy path vanished' }

# -NoNexus has to mean NO network, including the stored-credential path.
if ($mmConsole -match '(?i)unique ids|Credential Manager') {
    Bad 'manifest: -NoNexus makes no network call' "the tool still went looking for a key or ids:`n$mmConsole"
} else {
    Ok 'manifest: -NoNexus makes no network call'
}

# A manifest exists to be handed to somebody else, and the staging root it was
# built from carries the Windows username. Nobody proof-reads a header before
# pasting, so the safe form has to be the default one.
#
# BOTH outputs, not just the HTML. The markdown is the one that gets pasted into
# a Discord thread, and it names the staging root in its own header line - that
# leak shipped while the HTML header was already redacted.
$mmHtml = Get-Content -LiteralPath $htmOut -Raw
$mmLeaks = @(
    if ($mm     -match "(?i)\\$([regex]::Escape($env:USERNAME))\b") { 'the Windows username is in the markdown' }
    if ($mmHtml -match "(?i)\\$([regex]::Escape($env:USERNAME))\b") { 'the Windows username is in the HTML' }
    if ($mm     -match [regex]::Escape($env:USERPROFILE))           { 'the full profile path is in the markdown' }
    if ($mmHtml -match [regex]::Escape($env:USERPROFILE))           { 'the full profile path is in the HTML' }
)
if ($mmLeaks) { Bad 'manifest: both outputs redact the staging path by default' ($mmLeaks -join "`n") }
else          { Ok  'manifest: both outputs redact the staging path by default' }

# And -NoRedact has to actually turn it off in both, or the switch is a lie in
# whichever output forgot it. The fixture lives under the temp dir, which is
# inside the profile path, so an un-redacted header must contain it verbatim.
$mdPlain  = Join-Path $sandbox 'manifest-plain.md'
$htmPlain = Join-Path $sandbox 'manifest-plain.html'
& $manifestTool -StagingRoot $stage -Out $mdPlain -HtmlOut $htmPlain -NoNexus -NoRedact `
    -CachePath (Join-Path $sandbox 'mm-cache.json') -OverridePath (Join-Path $sandbox 'nsfw.json') *>$null
$plainMd   = Get-Content -LiteralPath $mdPlain  -Raw
$plainHtml = Get-Content -LiteralPath $htmPlain -Raw
$notRestored = @(
    if ($plainMd   -notmatch [regex]::Escape($env:USERPROFILE)) { 'the markdown was still redacted with -NoRedact' }
    if ($plainHtml -notmatch [regex]::Escape($env:USERPROFILE)) { 'the HTML was still redacted with -NoRedact' }
)
if ($notRestored) { Bad 'manifest: -NoRedact restores the real staging path' ($notRestored -join "`n") }
else              { Ok  'manifest: -NoRedact restores the real staging path' }

# A manifest of any real load order is far past Discord's message cap, and the
# same rule applies as to the profile: an over-long message is refused, not
# trimmed. The tool cannot make an 800-mod inventory pasteable, so it says the
# size and names the two things that do work.
$bigStage = Join-Path $sandbox 'staging-big'
1..40 | ForEach-Object { New-StagedMod -Root $bigStage -Folder "Padding Mod $_-$(1000 + $_)-1-0-1750000000" -Files @('archive\pc\mod\p.archive') }
$bigMdOut = Join-Path $sandbox 'manifest-big.md'
$bigConsole = Get-AllOutput {
    & $manifestTool -StagingRoot $bigStage -Out $bigMdOut -NoHtml -NoNexus `
        -CachePath (Join-Path $sandbox 'mm-cache.json') -OverridePath (Join-Path $sandbox 'nsfw.json')
}
$bigChars = (Get-Content -LiteralPath $bigMdOut -Raw).Length
if ($bigChars -le 2000) {
    Bad 'manifest: an unpasteable markdown says so' `
        "40 mods only produced $bigChars characters, so the notice was never reachable - the test proves nothing"
} elseif ($bigConsole -match '2000') {
    Ok 'manifest: an unpasteable markdown says so'
} else {
    Bad 'manifest: an unpasteable markdown says so' `
        "$bigChars characters written and nothing said about the cap:`n$bigConsole"
}

# =============================================================== feedback ====
#
# The report is written FOR a stranger on the internet, by a tool the user did
# not read, out of text they did not check. Three ways that goes wrong, all of
# them silent: it carries their username, it is too long for the channel it was
# built for, or it states a fact nobody gave it.

$reportTool = Join-Path $Root 'skills\cyberwise-feedback\tools\New-ProblemReport.ps1'
$prOut      = Join-Path $sandbox 'problem-report.md'
$prDiscord  = [IO.Path]::ChangeExtension($prOut, '.discord.md')

# A stack trace is the realistic way a full path reaches a report - the user
# pastes one in without reading it. Redaction has to cover the whole document,
# not the fields the tool happens to know about.
$prError = @"
Get-Content: $env:USERPROFILE\repos\cyberwise\skills\cyberwise-hotkeys\tools\Get-Hotkeys.ps1:212
Cannot find path '$env:USERPROFILE\Documents\nope.xml' because it does not exist.
"@
$prDetail = (1..60 | ForEach-Object { "Line $_ of a long description that somebody pasted in without trimming it." }) -join "`n"

$prConsole = Get-AllOutput {
    & $reportTool -Summary 'the hotkey sheet shows a key I rebound' -Detail $prDetail `
        -Expected 'my binding, not the one the mod ships' -Area 'cyberwise-hotkeys' `
        -ErrorText $prError -Out $prOut
}
$prFull  = Get-Content -LiteralPath $prOut -Raw
$prShort = Get-Content -LiteralPath $prDiscord -Raw

$problems = @(
    if ($prFull -notmatch 'the hotkey sheet shows a key I rebound') { 'the summary is not in the report' }
    if ($prFull -notmatch '(?m)^## What happened')                  { 'no "what happened" section' }
    if ($prFull -notmatch '(?m)^## What I expected')                { 'no "what I expected" section' }
    if ($prFull -notmatch '(?m)^## Environment')                    { 'no environment block' }
    if ($prFull -notmatch 'cyberwise\s+\S')                         { 'the environment block names no cyberwise version' }
)
if ($problems) { Bad 'feedback: the report carries what the author needs' ($problems -join "`n") }
else           { Ok  'feedback: the report carries what the author needs' }

$prLeaks = @(
    if ($prFull  -match [regex]::Escape($env:USERPROFILE)) { 'the profile path survived into the full report' }
    if ($prShort -match [regex]::Escape($env:USERPROFILE)) { 'the profile path survived into the Discord form' }
    if ($prFull  -match "(?i)$([regex]::Escape($env:USERNAME))")  { 'the account name is in the full report' }
    if ($prShort -match "(?i)$([regex]::Escape($env:USERNAME))")  { 'the account name is in the Discord form' }
)
if ($prLeaks) { Bad 'feedback: a pasted stack trace is redacted too' ($prLeaks -join "`n") }
else          { Ok  'feedback: a pasted stack trace is redacted too' }

# The whole point of the second file. Discord refuses an over-long message, so
# one that does not fit is one that never arrives.
$prShortProblems = @(
    if ($prShort.Length -gt 2000)      { "the Discord form is $($prShort.Length) characters - it would be refused" }
    if ($prFull.Length -le 2000)       { 'the fixture was not long enough to need trimming - the test proves nothing' }
    if ($prShort -notmatch 'dropped')  { 'it trimmed silently, so the sender thinks they pasted everything' }
    if ($prShort -notmatch 'the hotkey sheet shows a key I rebound') { 'the summary was trimmed away - it took from the wrong end' }
)
if ($prShortProblems) { Bad 'feedback: the Discord form fits one message and says what it dropped' ($prShortProblems -join "`n") }
else                  { Ok  'feedback: the Discord form fits one message and says what it dropped' }

# "not provided" is a fact. A guessed game path produces a plausible report about
# a game nobody was playing, which is worse than a blank.
$prNoGame = Join-Path $sandbox 'pr-nogame.md'
& $reportTool -Summary 'x' -Out $prNoGame *>$null
$prNoGameText = Get-Content -LiteralPath $prNoGame -Raw
$prBogus = Join-Path $sandbox 'pr-bogus.md'
& $reportTool -Summary 'x' -GameRoot (Join-Path $sandbox 'no-such-game') -Out $prBogus *>$null
$prBogusText = Get-Content -LiteralPath $prBogus -Raw
$prGuesses = @(
    if ($prNoGameText -notmatch 'game patch\s+not provided') { 'with no -GameRoot it did not say the patch was not provided' }
    if ($prNoGameText -match 'game patch\s+\d+\.\d+')        { 'it reported a patch version nobody gave it' }
    if ($prBogusText  -match 'game patch\s+\d+\.\d+')        { 'a path with no game in it still produced a version' }
)
if ($prGuesses) { Bad 'feedback: an unknown game patch is reported as unknown' ($prGuesses -join "`n") }
else            { Ok  'feedback: an unknown game patch is reported as unknown' }

# ================================================================ hotkeys ====
#
# The flagship method rule is "never quote a mod's shipped defaults as the user's
# configuration". Get-Hotkeys is where that rule is implemented, across five
# separate stores, and it is the tool most likely to answer confidently and
# wrongly - a key it fails to find reads as a key that is FREE.

$hk = New-FixtureGame -Name 'hotkeys' -Archives @() -NoModlist
New-Item -ItemType Directory -Path (Join-Path $hk 'r6\input') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $hk 'r6\cache') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $hk 'r6\config') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $hk 'red4ext\plugins\mod_settings') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $hk 'bin\x64\plugins\cyber_engine_tweaks') -Force | Out-Null

# The mod SHIPS F3, and declares the binding overridable.
Set-Content -LiteralPath (Join-Path $hk 'r6\input\TestMod.xml') @'
<?xml version="1.0" encoding="UTF-8"?>
<bindings>
  <context name="Exploration">
    <action name="TestMod_Toggle" map="TestMod_Toggle_Button"/>
  </context>
  <mapping name="TestMod_Toggle_Button" type="Button">
    <button id="IK_F3" overridableUI="testModHotkey"/>
  </mapping>
  <mapping name="TestMod_Grouped_Button" type="Button">
    <button id="grpTest"/>
  </mapping>
</bindings>
'@

# A buttonGroup is an indirection: the mapping names a group, not a key.
Set-Content -LiteralPath (Join-Path $hk 'r6\cache\inputUserMappings.xml') @'
<?xml version="1.0" encoding="UTF-8"?>
<root>
  <buttonGroup id="grpTest">
    <button id="IK_F5"/>
  </buttonGroup>
</root>
'@

# THE BASE GAME'S OWN MAPPINGS, in r6\config (not r6\cache above, which is a
# different file for a different purpose). This fixture had none, which is why
# nothing here noticed that a key the GAME binds was being reported as bound to
# nothing at all. IK_MiddleMouse really does carry overridableUI="combatGadget"
# in the shipped file, and really is what a middle click does.
Set-Content -LiteralPath (Join-Path $hk 'r6\config\inputUserMappings.xml') @'
<?xml version="1.0" encoding="UTF-8"?>
<bindings>
  <mapping name="CombatGadget" type="Button">
    <button id="IK_MiddleMouse" overridableUI="combatGadget"/>
  </mapping>
  <mapping name="Tagging" type="Button">
    <button id="IK_MiddleMouse" overridableUI="tag"/>
  </mapping>
</bindings>
'@

# ...and the USER actually rebound it to F7. This is the value that must win.
Set-Content -LiteralPath (Join-Path $hk 'red4ext\plugins\mod_settings\user.ini') @'
[TestMod.Config]
testModHotkey = IK_F7
'@

# CET packs a virtual-key code into the high bits, and ships keys that differ
# only in case. Without -AsHashtable, ConvertFrom-Json throws on those and the
# whole harvest dies - so this fixture is really testing that it does not.
$vkA = [long]65 -shl 48    # 'A'
$vkB = [long]66 -shl 48    # 'B'
Set-Content -LiteralPath (Join-Path $hk 'bin\x64\plugins\cyber_engine_tweaks\bindings.json') @"
{
  "testcet": {
    "HideMeshes": "$vkA",
    "hideMeshes": "$vkB",
    "NeverSet": "0"
  }
}
"@

$hkTool = Join-Path $Root 'skills\cyberwise-hotkeys\tools\Get-Hotkeys.ps1'
$bind = $null
$hkErr = $null
try { $bind = @(& $hkTool -GameRoot $hk 3>$null) } catch { $hkErr = $_.Exception.Message }

if ($hkErr) {
    Bad 'hotkeys: the five-store harvest survives a case-colliding bindings.json' "the tool threw: $hkErr"
} else {
    Ok 'hotkeys: the five-store harvest survives a case-colliding bindings.json'

    $toggle = $bind | Where-Object { $_.Action -match '(?i)toggle' } | Select-Object -First 1
    if (-not $toggle) {
        Bad "hotkeys: the user's rebind beats the mod's shipped default" 'the overridable binding never appeared at all'
    } else {
        $problems = @(
            if ($toggle.Key -notmatch '(?i)F7') { "reported '$($toggle.Key)', but user.ini rebound it to F7" }
            if ($toggle.Key -match  '(?i)F3')   { "reported the SHIPPED default F3 as if it were the user's setting" }
            if ($toggle.Source -notmatch '(?i)your setting') { "labelled the source '$($toggle.Source)' rather than the user's own setting" }
        )
        if ($problems) { Bad "hotkeys: the user's rebind beats the mod's shipped default" ($problems -join "`n") }
        else           { Ok  "hotkeys: the user's rebind beats the mod's shipped default" }
    }

    $grouped = $bind | Where-Object { $_.Action -match '(?i)grouped' } | Select-Object -First 1
    if ($grouped -and $grouped.Key -match '(?i)F5') { Ok 'hotkeys: a buttonGroup indirection resolves to its key' }
    else { Bad 'hotkeys: a buttonGroup indirection resolves to its key' "expected F5 from the cache's buttonGroup, got '$($grouped.Key)'" }

    # 0 means unbound in CET's packing. Reporting it as a real binding would tell
    # the user a free key is taken.
    if ($bind | Where-Object { $_.Action -match '(?i)never ?set' }) {
        Bad 'hotkeys: a CET value of 0 is treated as unbound' 'an unbound CET entry was reported as a live binding'
    } else {
        Ok 'hotkeys: a CET value of 0 is treated as unbound'
    }
}

# The sheet's markdown twin, built from the same harvest. A key sheet is the
# thing people paste when asking why a bind does nothing, so what it must not do
# is lose a row or break its own table - a pipe inside a key name ends the cell
# early and every column after it shifts.

$sheetTool = Join-Path $Root 'skills\cyberwise-hotkeys\tools\New-HotkeySheet.ps1'
$hkMd   = Join-Path $sandbox 'hotkeys.md'
$hkHtml = Join-Path $sandbox 'hotkeys.html'
# -MouseProfileRoot at an EMPTY folder, deliberately. The sheet reads iCUE
# profiles by default, and without this the suite would read whatever Corsair
# profiles happen to be on the machine running it - a test that passes or fails
# depending on the tester's mouse is not a test.
$cueEmpty = Join-Path $sandbox 'cue-empty'
New-Item -ItemType Directory -Path $cueEmpty -Force | Out-Null
$sheetOut = Get-AllOutput { & $sheetTool -GameRoot $hk -Out $hkHtml -Md $hkMd -MouseProfileRoot $cueEmpty }
$hkMdText = Get-Content -LiteralPath $hkMd -Raw

$hkMdBad = @(
    if ($hkMdText -notmatch '(?m)^\| Key \| Action \| Mod \|') { 'no binding table in the markdown' }
    # F7 is the user's own rebind; F5 comes from the buttonGroup indirection.
    # Both are in the harvest, so both have to survive the render.
    if ($hkMdText -notmatch 'F7') { "the user's rebound key is missing from the markdown" }
    # Every row must have the same number of cells as the header, or the table
    # collapses in every renderer that is stricter than GitHub.
    foreach ($row in ([regex]::Matches($hkMdText, '(?m)^\|.*\|$') | ForEach-Object { $_.Value })) {
        if ($row -notmatch '^\| --- ' -and (($row -split '(?<!\)\|').Count -ne 5)) { "a table row has the wrong cell count: $row" }
    }
)
if ($hkMdBad) { Bad 'hotkeys: the markdown sheet is a well-formed table of the same bindings' (($hkMdBad | Select-Object -Unique) -join "`n") }
else          { Ok  'hotkeys: the markdown sheet is a well-formed table of the same bindings' }

# ------------------------------------------------- the programmable-mouse layer
#
# A mouse profile is a LAYER over the five stores, not a sixth store: the device
# sends a keystroke and the game interprets it. So the thing under test is not
# "can it read the XML" - it is whether the JOIN lands, because the join is the
# only thing that can report a button whose keystroke is bound to nothing. Such
# a button looks identical to a working one in iCUE and does nothing in game.
#
# The fixture reproduces the shape iCUE 5 actually writes: cereal's XML with
# <valueN> slots, an action split into <first> (label + keyName) and <second>
# (physical button + event), and the device name as a <key> sibling.

$cueRoot = Join-Path $sandbox 'cue'
New-Item -ItemType Directory -Path $cueRoot -Force | Out-Null

function New-CueAction {
    param([int]$N, [string]$Label, [string]$KeyName, [string]$Button)
    @"
            <value$N>
              <first>
                <ptr_wrapper>
                  <data>
                    <base><name>$Label</name></base>
                    <keyName>$KeyName</keyName>
                  </data>
                </ptr_wrapper>
              </first>
              <second>
                <key>$Button</key>
                <layer>StandardLayer</layer>
                <event>Click</event>
              </second>
            </value$N>
"@
}

# LIVE      -> a key a fixture mod really binds (F7, the user's own rebind)
# DEAD      -> a key nothing on this install binds. The finding.
# VERBATIM  -> a keyName the translation table has never seen. It must pass
#              through unchanged rather than being guessed at from the pattern.
# UNASSIGNED-> an action left on no button at all.
$cueActions = @(
    (New-CueAction 0 'Do The Thing'  'F7'                   'MouseG1')
    (New-CueAction 1 'Lean Right'    'PeriodAndBiggerThan'  'MouseG2')
    (New-CueAction 2 'Nothing Here'  'KeypadPlus'           'MouseG3')
    (New-CueAction 3 'Odd Key'       'SomeKeyIcueInvented'  'MouseG4')
    (New-CueAction 4 'Orphan'        'BracketLeft'          '')
    # VANILLA -> a key NO mod binds, but the BASE GAME does. Not a finding, and
    # the sheet must not call it one. This is the case that shipped wrong.
    (New-CueAction 5 'Use Gadget'    'MiddleMouse'          'MouseG7')
) -join ''

Set-Content -LiteralPath (Join-Path $cueRoot '{aaaaaaaa-0000-0000-0000-000000000001}.cueprofiledata') @"
<?xml version="1.0" encoding="UTF-8"?>
<cereal>
  <profile>
    <name>FixtureGame</name>
    <id>{aaaaaaaa-0000-0000-0000-000000000001}</id>
    <linkedProgramsPaths size="dynamic">
      <value0>X:/fixture/bin/x64/Cyberpunk2077.exe</value0>
    </linkedProgramsPaths>
    <properties size="dynamic">
      <value0>
        <key>Mouse</key>
        <value>
          <properties size="dynamic">
            <value0>
              <key>FIXTURE MOUSE</key>
              <value>
                <ptr_wrapper>
                  <data>
                    <actions size="dynamic">
$cueActions
                    </actions>
                  </data>
                </ptr_wrapper>
              </value>
            </value0>
          </properties>
        </value>
      </value0>
    </properties>
  </profile>
</cereal>
"@

# A second profile with MORE remaps but NO link to the game. The linked one must
# still win - "most remaps" is the fallback, not the rule, and getting that
# backwards silently reports somebody's spreadsheet macros as their game keys.
Set-Content -LiteralPath (Join-Path $cueRoot '{aaaaaaaa-0000-0000-0000-000000000002}.cueprofiledata') @"
<?xml version="1.0" encoding="UTF-8"?>
<cereal>
  <profile>
    <name>SpreadsheetProfile</name>
    <id>{aaaaaaaa-0000-0000-0000-000000000002}</id>
    <linkedProgramsPaths size="dynamic"/>
    <properties size="dynamic">
      <value0>
        <key>Mouse</key>
        <value>
          <properties size="dynamic">
            <value0>
              <key>FIXTURE MOUSE</key>
              <value>
                <ptr_wrapper>
                  <data>
                    <actions size="dynamic">
$((0..5 | ForEach-Object { New-CueAction $_ "Macro $_" 'A' "MouseG$($_ + 1)" }) -join '')
                    </actions>
                  </data>
                </ptr_wrapper>
              </value>
            </value0>
          </properties>
        </value>
      </value0>
    </properties>
  </profile>
</cereal>
"@

$cueTool = Join-Path $Root 'skills\cyberwise-hotkeys\tools\Get-MouseProfile.ps1'
$cue = $null; $cueErr = $null
try { $cue = @(& $cueTool -Root $cueRoot -ProfileName 'FixtureGame' 3>$null) } catch { $cueErr = $_.Exception.Message }

if ($cueErr) {
    Bad 'mouse: an iCUE profile is read into button / key / label rows' "the tool threw: $cueErr"
} else {
    $cueBad = @(
        if ($cue.Count -ne 6) { "expected 6 actions, got $($cue.Count)" }
        $g2 = $cue | Where-Object { $_.Action -eq 'Lean Right' } | Select-Object -First 1
        if (-not $g2)                 { 'the Lean Right action was not found at all' }
        elseif ($g2.Button -ne 'G2')  { "MouseG2 was reported as '$($g2.Button)', not G2" }
        # The whole reason a translation table exists: nobody reads
        # `PeriodAndBiggerThan` as a key, and it can never match a store.
        elseif ($g2.Key -ne '.')      { "PeriodAndBiggerThan was rendered '$($g2.Key)', not '.'" }
        $odd = $cue | Where-Object { $_.Action -eq 'Odd Key' } | Select-Object -First 1
        if ($odd -and $odd.Key -ne 'SomeKeyIcueInvented') {
            "an unknown keyName was rewritten to '$($odd.Key)' - it must pass through verbatim, never be guessed"
        }
        $orph = $cue | Where-Object { $_.Action -eq 'Orphan' } | Select-Object -First 1
        if (-not $orph)        { 'an action assigned to no button was dropped - "on no button" is a finding, not noise' }
        elseif ($orph.Button)  { "an unassigned action was given the button '$($orph.Button)'" }
    )
    if ($cueBad) { Bad 'mouse: an iCUE profile is read into button / key / label rows' (($cueBad | Where-Object { $_ }) -join "`n") }
    else         { Ok  'mouse: an iCUE profile is read into button / key / label rows' }
}

# MOST PEOPLE OWN NO CORSAIR DEVICE. Every one of these must be a warning and an
# empty result, never an error - a hotkey sheet that refuses to build because the
# user has the wrong brand of mouse is a worse tool than one that never mentioned
# mice at all.
$cueMissing = Join-Path $sandbox 'cue-absent'
$cueJunk    = Join-Path $sandbox 'cue-junk'
New-Item -ItemType Directory -Path $cueJunk -Force | Out-Null
Set-Content -LiteralPath (Join-Path $cueJunk '{bbbbbbbb-0000-0000-0000-000000000001}.cueprofiledata') 'not xml <<<' -NoNewline

$degrade = @()
foreach ($case in @(
        @{ Path = $cueMissing;  Why = 'a folder that does not exist' }
        @{ Path = $cueEmpty;    Why = 'a folder with no profiles in it' }
        @{ Path = $cueJunk;     Why = 'a profile that is not readable XML' })) {
    try {
        $r = @(& $cueTool -Root $case.Path 3>$null)
        if ($r.Count) { $degrade += "$($case.Why): returned $($r.Count) row(s) instead of none" }
    } catch {
        $degrade += "$($case.Why): THREW '$($_.Exception.Message)' instead of reporting no profiles"
    }
}
if ($degrade) { Bad 'mouse: no Corsair device degrades to a clean empty result' ($degrade -join "`n") }
else          { Ok  'mouse: no Corsair device degrades to a clean empty result' }

# The join, which is the entire point. Same fixture install as above: F7 is the
# user's own rebind and must resolve; Numpad + is bound by nothing and must be
# called out as a dead button rather than quietly rendered as if it worked.
$hkMouseMd   = Join-Path $sandbox 'hotkeys-mouse.md'
$hkMouseHtml = Join-Path $sandbox 'hotkeys-mouse.html'
$joinOut = Get-AllOutput { & $sheetTool -GameRoot $hk -Out $hkMouseHtml -Md $hkMouseMd -MouseProfileRoot $cueRoot }
$joinMd  = Get-Content -LiteralPath $hkMouseMd -Raw
$joinHtml = Get-Content -LiteralPath $hkMouseHtml -Raw

$joinBad = @(
    if ($joinMd -notmatch '(?m)^## Mouse buttons') { 'the mouse section is missing from the sheet entirely' }
    # The linked profile must win over the one with more remaps.
    if ($joinMd -match 'SpreadsheetProfile')       { 'the profile NOT linked to the game was chosen' }
    if ($joinMd -notmatch 'FixtureGame')           { 'the sheet does not name which profile the rows came from' }
    # G1 sends F7; F7 is the user's rebind of the fixture mod. If this row does
    # not carry the mod's action, the join is not happening and every row on the
    # panel is just the label the user typed into iCUE.
    if ($joinMd -notmatch '(?m)^\| G1[^|]*\|[^|]*F7[^|]*\|\s*\S') { 'G1 -> F7 did not resolve to the binding F7 actually has' }
    # And the finding: a button sending a key nothing binds.
    if ($joinMd -notmatch '(?m)^\| G3.*nothing on disk binds this key') { 'a button sending an unbound key was not reported as dead' }
    if ($joinOut -notmatch 'nothing on disk is bound to') { 'the dead button was not mentioned at generation time' }
    if ($joinHtml -notmatch 'class="prow dead"')          { 'the dead button is not marked in the HTML' }
)
if ($joinBad) { Bad 'mouse: the button -> key -> binding join resolves, and names dead buttons' ($joinBad -join "`n") }
else          { Ok  'mouse: the button -> key -> binding join resolves, and names dead buttons' }

# A KEY BOUND BY THE GAME AND BY A MOD SHOWS BOTH, GAME FIRST.
#
# The sheet used to print the mod's action alone whenever a mod claimed the key,
# so a thumb button sending X read "Sleep in vehicle" when what it ALSO does -
# every time, unconditionally - is "Use consumable". What a button does includes
# what the game does with it, and the owner asked for the game's line first
# (2026-12-06) because that is the one that always fires.
#
# Own copy of the fixture, so the extra vanilla claim cannot shift what the
# tests above see: here the base game ALSO binds F7, the key G1 sends.
$hkBoth = Join-Path $sandbox 'hotkeys-both'
Copy-Item -LiteralPath $hk -Destination $hkBoth -Recurse -Force
Set-Content -LiteralPath (Join-Path $hkBoth 'r6\config\inputUserMappings.xml') @'
<?xml version="1.0" encoding="UTF-8"?>
<bindings>
  <mapping name="QuickSave" type="Button">
    <button id="IK_F7" overridableUI="quickSave"/>
  </mapping>
</bindings>
'@
$bothMd   = Join-Path $sandbox 'hotkeys-both.md'
$bothHtml = Join-Path $sandbox 'hotkeys-both.html'
$null = Get-AllOutput { & $sheetTool -GameRoot $hkBoth -Out $bothHtml -Md $bothMd -MouseProfileRoot $cueRoot -WikiBundle $cueEmpty }
$bothMdText   = Get-Content -LiteralPath $bothMd -Raw
$bothHtmlText = Get-Content -LiteralPath $bothHtml -Raw
$g1Md = ([regex]::Match($bothMdText, '(?m)^\| G1[^\r\n]*')).Value
$bothBad = @(
    if (-not $g1Md) { 'no G1 row in the markdown sheet' }
    else {
        $gi = $g1Md.IndexOf('(base game)')
        if ($gi -lt 0) { "the base game's own action on F7 is missing from G1: $g1Md" }
        elseif ($g1Md -notmatch '(?i)Quick save \(base game\)') { "the base game action is not named: $g1Md" }
        # Something other than the base game must ALSO be there, and AFTER it.
        $rest = $g1Md.Substring($gi + '(base game)'.Length)
        if ($rest -notmatch ';\s*\S+[^|]*\([^)]+\)') { "the mod's action on F7 was dropped, or came before the game's: $g1Md" }
    }
    # The HTML path is a separate renderer and has to agree.
    $hrow = [regex]::Match($bothHtmlText, '(?s)data-hid="button: G1".*?</div>').Value
    if (-not $hrow) { 'no G1 row in the HTML sheet' }
    else {
        $ems = @([regex]::Matches($hrow, '<em>([^<]*)</em>') | ForEach-Object { $_.Groups[1].Value })
        if ($ems.Count -lt 2)          { "the HTML G1 row carries $($ems.Count) attribution(s), not the game's AND the mod's" }
        elseif ($ems[0] -ne 'base game') { "the HTML G1 row puts '$($ems[0])' before the base game" }
    }
)
if ($bothBad) { Bad 'sheet: a key the game AND a mod bind shows both, base game first' ($bothBad -join "`n") }
else          { Ok  'sheet: a key the game AND a mod bind shows both, base game first' }

# ------------------------------------------- where the buttons physically are
#
# A pad is an ARRANGEMENT. A flat list of twelve rows throws away the one
# property that makes it usable without looking - where the button is under the
# thumb - so the sheet draws the grid when it knows the geometry.
#
# The geometry does NOT live in the tool. A registry of every peripheral shipped
# with the code is a database that rots, and the device it is guaranteed not to
# know is the one the person asking owns. It lives in that person's wiki bundle,
# which makes two things worth testing rather than one: that a described device
# resolves to the right cells, and that an UNDESCRIBED one degrades to exactly
# the list the sheet produced before any of this existed. The second is the
# common case - most people own no programmable device at all - and it is the
# one that would fail silently.

. (Join-Path $Root 'skills\cyberwise-hotkeys\tools\DeviceGeometry.ps1')

function Get-CellAt { param($G, [int]$R, [int]$C)
    $h = @($G.Cells | Where-Object { $_.Row -eq $R -and $_.Col -eq $C })
    if ($h.Count -eq 1) { $h[0].Label } elseif ($h.Count) { "AMBIGUOUS($($h.Count))" } else { '' }
}

# The owner's own device, described exactly as their bundle describes it:
# 1 bottom-left, 2 above 1, 4 to the right of 1 - four columns of three.
$scimitar = Resolve-DeviceLayout @{
    name = 'Fixture Scimitar'; surface = 'side keypad'
    columns = '4'; rows = '3'; origin = 'bottom-left'; flow = 'column'
    first = '1'; prefix = 'G'; count = '12'
}
$geoBad = @(
    if (-not $scimitar)                     { 'a fully specified device did not resolve at all' }
    else {
        if (@($scimitar.Cells).Count -ne 12) { "expected 12 keys, got $(@($scimitar.Cells).Count)" }
        # The three placements the owner actually stated, and the corner that
        # falls out of them. Getting `flow` backwards still produces a tidy
        # 4x3 grid, which is why the CORNERS have to be asserted and not the
        # dimensions.
        if ((Get-CellAt $scimitar 2 0) -ne 'G1')  { "bottom-left is $(Get-CellAt $scimitar 2 0), not G1" }
        if ((Get-CellAt $scimitar 1 0) -ne 'G2')  { "the key above G1 is $(Get-CellAt $scimitar 1 0), not G2" }
        if ((Get-CellAt $scimitar 2 1) -ne 'G4')  { "the key right of G1 is $(Get-CellAt $scimitar 2 1), not G4" }
        if ((Get-CellAt $scimitar 0 3) -ne 'G12') { "top-right is $(Get-CellAt $scimitar 0 3), not G12" }
    }
)
# Nothing in the schema may be mouse-shaped: a Stream Deck is the same
# abstraction and must need no second format.
$deck = Resolve-DeviceLayout @{ name = 'Fixture Deck'; columns = '5'; rows = '3'; origin = 'top-left'; flow = 'row' }
$geoBad += @(
    if (-not $deck) { 'a row-flow grid numbered from the top left did not resolve' }
    else {
        if ((Get-CellAt $deck 0 0) -ne '1')  { "deck top-left is '$(Get-CellAt $deck 0 0)', not 1" }
        if ((Get-CellAt $deck 0 4) -ne '5')  { "deck top-right is '$(Get-CellAt $deck 0 4)', not 5" }
        if ((Get-CellAt $deck 2 0) -ne '11') { "deck bottom-left is '$(Get-CellAt $deck 2 0)', not 11" }
    }
)
# An irregular surface draws itself rather than growing the schema a
# hole-punching field, and a hole is an ABSENT key, not a key called '.'.
$holey = Resolve-DeviceLayout @{ name = 'Holey'; prefix = 'G'; map = "7 8 9`n4 . 6`n1 2 3" }
$geoBad += @(
    if (-not $holey) { 'a map-described surface did not resolve' }
    else {
        if (@($holey.Cells).Count -ne 8)      { "the map has 8 keys and a hole; got $(@($holey.Cells).Count) keys" }
        if ((Get-CellAt $holey 1 1) -ne '')   { "the hole came back as a key: '$(Get-CellAt $holey 1 1)'" }
        if ((Get-CellAt $holey 2 0) -ne 'G1') { "map bottom-left is '$(Get-CellAt $holey 2 0)', not G1" }
        if ((Get-CellAt $holey 0 2) -ne 'G9') { "map top-right is '$(Get-CellAt $holey 0 2)', not G9" }
    }
)
if ($geoBad) { Bad 'geometry: a described device resolves to keys in the right corners' (($geoBad | Where-Object { $_ }) -join "`n") }
else         { Ok  'geometry: a described device resolves to keys in the right corners' }

# DEGRADING IS THE NORMAL CASE and every one of these must be a null, never an
# error and never a guessed grid.
$geoRoot = Join-Path $sandbox 'devwiki'
New-Item -ItemType Directory -Path $geoRoot -Force | Out-Null
Set-Content -LiteralPath (Join-Path $geoRoot 'devices.md') @"
---
type: Environment
title: Fixture devices
---

``````device
match: FIXTURE MOUSE
name: Fixture Pad
surface: side keypad
columns: 2
rows: 3
origin: bottom-left
flow: column
first: 1
prefix: G
count: 6
``````

``````device
match: HALF A DEVICE
name: Not enough to draw
origin: bottom-left
``````
"@

$degradeGeo = @()
foreach ($case in @(
        @{ n = 'a bundle that does not exist'; b = (Join-Path $sandbox 'no-such-wiki'); d = 'FIXTURE MOUSE' }
        @{ n = 'a bundle with no device article'; b = $cueEmpty;  d = 'FIXTURE MOUSE' }
        @{ n = 'a device no block matches';      b = $geoRoot;    d = 'SOME OTHER BRAND' }
        @{ n = 'an empty device name';           b = $geoRoot;    d = '' }
        @{ n = 'a block with no dimensions';     b = $geoRoot;    d = 'HALF A DEVICE' })) {
    try {
        $g = Get-DeviceGeometry -Name $case.d -Bundle $case.b -WarningAction SilentlyContinue
        if ($null -ne $g) { $degradeGeo += "$($case.n): returned a layout instead of nothing" }
    } catch {
        $degradeGeo += "$($case.n): THREW '$($_.Exception.Message)' instead of returning nothing"
    }
}
if ($degradeGeo) { Bad 'geometry: an undescribed device degrades to nothing, never an error' ($degradeGeo -join "`n") }
else             { Ok  'geometry: an undescribed device degrades to nothing, never an error' }

# A DESCRIBED device must resolve whichever way the file was SAVED, and this is
# not a nicety. `$` in .NET multiline mode matches before the `\n`, which is
# after the `\r` of a CRLF pair, so a closing fence in a Windows-line-ended file
# matched nothing and every block in it was invisible. Notepad, most Windows
# editors and Set-Content all write CRLF, and this article exists precisely to
# be hand-edited - so CRLF is the NORMAL case, not an edge one. The failure was
# silent: a correct, readable article, and a sheet that quietly drew a list.
$eolBad = @()
foreach ($eol in @("`n", "`r`n")) {
    $b = Join-Path $sandbox ('eolwiki-' + $eol.Length)
    New-Item -ItemType Directory -Path $b -Force | Out-Null
    $lines = @('---', 'type: Environment', 'title: EOL fixture', '---', '',
               ('`' * 3 + 'device'), 'match: EOL MOUSE', 'columns: 2', 'rows: 2',
               'origin: top-left', 'flow: row', 'prefix: G', ('`' * 3), '')
    [IO.File]::WriteAllText((Join-Path $b 'devices.md'), ($lines -join $eol))
    $g = Get-DeviceGeometry -Name 'EOL MOUSE' -Bundle $b -WarningAction SilentlyContinue
    $what = if ($eol -eq "`n") { 'LF' } else { 'CRLF' }
    if (-not $g) { $eolBad += "a $what-terminated devices.md resolved to no geometry at all" }
    elseif (@($g.Cells).Count -ne 4) { $eolBad += "a $what-terminated devices.md gave $(@($g.Cells).Count) keys, not 4" }
}
if ($eolBad) { Bad 'geometry: a device article resolves whichever line endings it was saved with' ($eolBad -join "`n") }
else         { Ok  'geometry: a device article resolves whichever line endings it was saved with' }

# End to end: the same fixture profile, once with geometry and once without.
# The pad must carry the JOIN and mark the dead key, and must not ALSO list the
# keys it drew - the flat list existed to substitute for the grid, not to sit
# under it. Without geometry the sheet has to be the list it always was.
$padHtmlPath  = Join-Path $sandbox 'hotkeys-pad.html'
$flatHtmlPath = Join-Path $sandbox 'hotkeys-flat.html'
$null = Get-AllOutput { & $sheetTool -GameRoot $hk -Out $padHtmlPath  -MouseProfileRoot $cueRoot -WikiBundle $geoRoot }
$null = Get-AllOutput { & $sheetTool -GameRoot $hk -Out $flatHtmlPath -MouseProfileRoot $cueRoot -WikiBundle $cueEmpty }
$padText  = Get-Content -LiteralPath $padHtmlPath  -Raw
$flatText = Get-Content -LiteralPath $flatHtmlPath -Raw

$padBad = @(
    if ($padText -notmatch 'class="pad"') { 'no pad was drawn for a device the bundle describes' }
    # G1 bottom-left of a 2x3, G3 top-left, G4 bottom-right - stated as
    # coordinates in the markup rather than left to source order.
    if ($padText -notmatch '(?s)grid-row:3;grid-column:1"[^>]*>\s*<span class="pkb">G1<') { 'G1 is not in the bottom-left cell' }
    if ($padText -notmatch '(?s)grid-row:1;grid-column:1"[^>]*>\s*<span class="pkb">G3<') { 'G3 is not in the top-left cell' }
    if ($padText -notmatch '(?s)grid-row:3;grid-column:2"[^>]*>\s*<span class="pkb">G4<') { 'G4 is not in the bottom-right cell' }
    # A SEAT WITH NOTHING ON IT IS NOT DRAWN. It used to be, and it cost a full
    # cell - the same width as a key carrying an action - to say "not assigned",
    # which the owner already knows, being the one who did not assign it.
    if ($padText -match 'class="pk free"')       { 'an unassigned seat is still drawn on the pad' }
    if ($padText -match '<span class="pkb">G5<') { 'a seat the profile never assigns was drawn anyway' }
    if ($padText -match '<span class="pkb">G6<') { 'a seat the profile never assigns was drawn anyway' }
    # AND THE GEOMETRY STAYS HONEST, which is the half that could regress
    # silently: omitting a key must leave its POSITION empty, never let the keys
    # after it slide up into the gap. The pad is only worth drawing while its
    # shape is the shape under the thumb. Two things carry that - the grid still
    # declares the DEVICE's size rather than the drawn subset's, and every key
    # still states its own coordinates instead of relying on source order.
    if ($padText -notmatch 'class="pad" style="--pc:2;--pr:3"') {
        'the pad no longer declares the device size, so dropped seats reflow the grid'
    }
    if (@([regex]::Matches($padText, 'class="pk[^"]*" style="grid-row:')).Count -ne 4) {
        'a drawn key lost its explicit grid position'
    }
    # THE FINDING. G3 sends Numpad + and nothing on this install binds it.
    if ($padText -notmatch '(?s)class="pk dead"[^>]*>\s*<span class="pkb">G3<') { 'the dead key is not marked dead in the grid' }
    # Read the G1 CELL, not the whole document: `.*?` across a page will happily
    # find the right words in the wrong cell and call the join proven.
    $g1 = [regex]::Match($padText, '(?s)<div class="pk"[^>]*>\s*<span class="pkb">G1<.*?</div>').Value
    if (-not $g1)                                { 'no G1 cell in the pad at all' }
    elseif ($g1 -notmatch 'F7')                  { 'the pad does not carry the keystroke each button sends' }
    # ...and what that keystroke is bound to. Without this the grid is just the
    # vendor's configurator redrawn.
    # "Do The Thing" is the iCUE LABEL, which is a note the user typed - asserting
    # on it would prove the sheet can echo the profile back. What has to be in
    # the cell is a resolved BINDING, so: a `pd` that is not the `pnone` that
    # means nothing binds this key.
    elseif ($g1 -notmatch 'class="pd">' -or $g1 -match 'pnone') {
        'the pad does not carry what the keystroke is actually bound to'
    }
    # Drawn once. A key on the pad must not also appear as a list row.
    if ($padText -match '<span class="pbtn">G1</span>') { 'a key drawn on the pad is listed a second time underneath it' }
    # AN ACTION ON NO BUTTON IS NOT LISTED AT ALL, and this assertion was
    # inverted on purpose rather than deleted.
    #
    # It used to require the opposite: the fallback list existed partly so an
    # action the user had left unassigned in iCUE still appeared somewhere. On
    # a real profile that turned out to be three rows of "-" occupying a
    # quarter of the mouse panel to report that nothing happens, and the sheet's
    # owner asked for them gone. An entry that cannot be pressed is not a
    # control, and the sheet is a thing you glance at mid-fight.
    #
    # The check stays, pointing the other way, so the rows cannot drift back in.
    if ($padText -match 'on no button, and nothing binds the key either') { 'an action assigned to no button is being listed; it should be omitted entirely' }
    if ($padText -match '<span class="pbtn">&mdash;</span>')              { 'an unassigned row (em-dash button) is still drawn' }
    if ($padText -match 'Off the pad - no arrangement to draw')           { 'the off-pad caption is back; the remaining buttons belong to the mouse panel without one' }
)
$padBad += @(
    if ($flatText -match 'class="pad"')                 { 'a pad was drawn for a device nothing in the bundle describes' }
    if ($flatText -notmatch '<span class="pbtn">G1</span>') { 'with no geometry the buttons are not listed either - the fallback lost them' }
)
if ($padBad) { Bad 'geometry: the pad draws the join and marks a dead key, and falls back to a list' ($padBad -join "`n") }
else         { Ok  'geometry: the pad draws the join and marks a dead key, and falls back to a list' }

# A KEY THE BASE GAME BINDS IS NOT A DEAD BUTTON.
#
# -IncludeBaseGame decides whether ~99 generic vanilla rows are SHOWN on a sheet
# about mods. It used to also decide whether the tool KNEW about them, and the
# consequence shipped: a mouse button sending Middle Mouse was printed as
# "nothing binds this key - does nothing in game" on a sheet whose own owner had
# labelled that button "Use Gadget". The game binds IK_MiddleMouse to
# combatGadget out of the box. The sheet was not merely unhelpful, it was
# asserting something false, in the red reserved for findings.
#
# Both halves are checked, because fixing one by breaking the other is the easy
# mistake: the vanilla claim must be VISIBLE on the button, and the 99 vanilla
# rows must still be ABSENT from the sheet.
$vanBad = @(
    if ($padText -match '(?s)<div class="prow[^"]*dead[^"]*"[^>]*data-hid="button: G7"') {
        'a button whose key the base game binds is marked dead'
    }
    if ($padText -notmatch 'Combat gadget') { 'the base game action is not shown for the button that sends its key' }
    if ($padText -notmatch 'base game')     { 'nothing attributes the binding to the base game' }
    # The whole point of the switch: the vanilla set informs, it does not fill
    # the page. Nothing here binds IK_F1, so if a vanilla row leaked into the
    # displayed table it would show up as an action nobody asked for.
    if ($padText -match 'class="row"[^>]*data-s="[^"]*game default') {
        'vanilla rows leaked into the sheet even though -IncludeBaseGame was not passed'
    }
)
if ($vanBad) { Bad 'sheet: a key the base game binds is never called dead' ($vanBad -join "`n") }
else         { Ok  'sheet: a key the base game binds is never called dead' }

# The regeneration prompt is reconstructed from the arguments rather than
# remembered, so it cannot drift from the file it sits in. It has to name the
# skill, name where the geometry lives, and carry the flags actually used - a
# regeneration that forgets the bundle silently loses the pad.
#
# The paths in it are checked in their DE-NAMED form. A cheatsheet gets
# screenshotted and posted, and every absolute path on it carries the home
# directory, which carries the account name. The substitution is
# `$env:USERPROFILE` rather than `~` because the command in the prompt still has
# to run when it is pasted back, and PowerShell expands the variable.
$deName = {
    param([string] $p)
    if ($p.StartsWith($env:USERPROFILE, [StringComparison]::OrdinalIgnoreCase)) {
        return '$env:USERPROFILE' + $p.Substring($env:USERPROFILE.Length)
    }
    return $p
}
$regenBad = @(
    if ($padText -notmatch 'id="regenprompt"')       { 'the sheet carries no regeneration prompt' }
    if ($padText -notmatch 'cyberwise-hotkeys')      { 'the prompt does not name the skill to load' }
    if ($padText -notmatch 'New-HotkeySheet\.ps1')   { 'the prompt does not name the tool to run' }
    if ($padText -notmatch [regex]::Escape((& $deName $geoRoot))) { 'the prompt does not say where the device geometry lives' }
    if ($padText -notmatch [regex]::Escape((& $deName $padHtmlPath))) { 'the prompt does not carry -Out, so a rerun would write somewhere else' }
    if ($padText -notmatch 'sheet-preferences\.md')  { 'the prompt does not name the article holding the hidden list, so a regeneration would silently un-hide everything' }
    if ($padText -notmatch '-Hide ')                 { 'the prompt carries no -Hide, so the hidden set cannot survive a regeneration' }
    if ($padText -match '-IncludeBaseGame')          { 'the prompt claims a switch this run did not use' }
    # It is a clipboard control, not a link: a file:// page can reach no agent,
    # and a deep link into a web session would land somewhere with no access to
    # this disk - a button that looks like it works and does not.
    if ($padText -match 'claude\.ai/new')            { 'the sheet offers a deep link that cannot reach the filesystem' }
)
if ($regenBad) { Bad 'sheet: the regeneration prompt names the skill, the bundle and the real flags' ($regenBad -join "`n") }
else           { Ok  'sheet: the regeneration prompt names the skill, the bundle and the real flags' }

# ------------------------------------------------- a page built to be shared
#
# NO ACCOUNT NAME ON IT, ANYWHERE. Not in the prose, not in the footer, not
# inside the prompt that is meant to be pasted into a chat window. The sandbox
# lives under %TEMP%, which is under the home directory, so a sheet built here
# is a real test of the substitution rather than a contrived one.
$nameBad = @(
    if ($env:USERPROFILE -and $padText -match [regex]::Escape($env:USERPROFILE)) {
        'the sheet prints the home directory, and therefore the account name'
    }
    if ($padText -notmatch [regex]::Escape('$env:USERPROFILE')) {
        'no path was de-named at all - the substitution is not running'
    }
)
if ($nameBad) { Bad 'sheet: no account name reaches a page built to be screenshotted' ($nameBad -join "`n") }
else          { Ok  'sheet: no account name reaches a page built to be screenshotted' }

# A FINDING EARNS A LINE. GOOD NEWS DOES NOT.
#
# Both of these were on the sheet and both were asked for out. One explained
# that a mouse emits keystrokes rather than performing game actions - which the
# owner knew, having configured the mouse. The other was a green sentence
# confirming there was nothing to report, on a page where every millimetre
# competes with a keycap. The dead button they replaced is flagged AT THE KEY,
# in red, which is where somebody actually looks.
$wordBad = @(
    if ($padText -match 'The mouse performs no game action') { 'the sheet still explains that a peripheral emits keystrokes' }
    if ($padText -match 'Every assigned button lands on')     { 'the green "everything is fine" line is still on the sheet' }
    if ($padText -match 'class="foot ok"' -or $padText -match '<b class="ok">') { 'a validation line survived in some other form' }
    # It is not enough to have deleted them - the facts they carried have to be
    # somewhere. One measured count line in the header carries all of it.
    if ($padText -notmatch 'id="counts"')    { 'nothing replaced the prose - the sheet no longer states its own size' }
    if ($padText -notmatch 'id="cAssigned"') { 'the count line does not carry the assigned count' }
    if ($padText -notmatch 'id="cDead"')     { 'the count line cannot report a dead key, which is the finding the prose used to carry' }
)
if ($wordBad) { Bad 'sheet: no peripheral lecture, and no green good-news line' ($wordBad -join "`n") }
else          { Ok  'sheet: no peripheral lecture, and no green good-news line' }

# ------------------------------------------------ hiding what you never press
#
# THE PART A PURE-JS IMPLEMENTATION GETS WRONG. localStorage makes hiding
# instant and survives a reload; it cannot survive a REGENERATION, because the
# next sheet is a different file built from disk. So the durable copy is an
# article in the user's wiki bundle - the same data layer the device geometry
# uses - and what is tested here is the round trip through it, because that is
# the half that silently un-hides everything when it breaks.
$prefBundle = Join-Path $sandbox 'prefwiki'
New-Item -ItemType Directory -Path $prefBundle -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $geoRoot 'devices.md') -Destination $prefBundle
$prefFile  = Join-Path $prefBundle 'sheet-preferences.md'
$hideHtml  = Join-Path $sandbox 'hotkeys-hide.html'
$hideMd    = Join-Path $sandbox 'hotkeys-hide.md'

# Take the entries to hide from the sheet's own markup rather than inventing
# them. The id in `data-hid` is the SAME STRING the article stores and the
# command line passes; hand-writing a fourth spelling here would test the test.
$allHids = @([regex]::Matches($padText, 'data-hid="([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
$padHid  = @($allHids | Where-Object { $_ -like 'button: G4*' })[0]
$rowHid  = @($allHids | Where-Object { $_ -like 'binding:*' })[0]

$hideBad = @()
if (-not $allHids.Count) { $hideBad += 'nothing on the sheet is hideable - there are no data-hid ids at all' }
if (-not $padHid)        { $hideBad += 'the pad key G4 carries no hide id' }
if (-not $rowHid)        { $hideBad += 'no keyboard row carries a hide id' }

if (-not $hideBad.Count) {
    # 1. WRITE. -Hide is authoritative: what it names becomes the hidden set.
    $wOut = Get-AllOutput { & $sheetTool -GameRoot $hk -Out $hideHtml -MouseProfileRoot $cueRoot -WikiBundle $prefBundle -Hide $rowHid, $padHid }
    if (-not (Test-Path -LiteralPath $prefFile)) {
        $hideBad += '-Hide wrote no preferences article, so nothing would survive a regeneration'
    } else {
        $pref = Get-Content -LiteralPath $prefFile -Raw
        if ($pref -notmatch '(?m)^\s*```\s*sheet-hidden\s*$') { $hideBad += 'the article has no sheet-hidden block' }
        foreach ($e in @($rowHid, $padHid)) {
            if ($pref -notmatch [regex]::Escape($e)) { $hideBad += "the article does not carry the entry '$e'" }
        }
        # It has to be readable BY A PERSON as well as by the regex, or the
        # promise that hiding is reversible without a tool is not true.
        if ($pref -notmatch '(?m)^type:\s*\S') { $hideBad += 'the article has no OKF frontmatter and would fail the bundle validator' }
    }

    # 2. READ BACK. A fresh run, no -Hide at all, must reach the same state from
    # the article alone - that IS surviving regeneration.
    $rOut  = Get-AllOutput { & $sheetTool -GameRoot $hk -Out $hideHtml -Md $hideMd -MouseProfileRoot $cueRoot -WikiBundle $prefBundle }
    $hText = Get-Content -LiteralPath $hideHtml -Raw
    if ($rOut -notmatch '2 entries from') { $hideBad += 'the second run did not report reading the hidden entries back' }

    # 3. OMITTED. Marked hidden in the markup, not deleted from it: the page's
    # own hidden list has to be able to offer them back, and it cannot offer
    # back an element that was never rendered.
    foreach ($e in @($rowHid, $padHid)) {
        $cell = [regex]::Match($hText, '<div class="([^"]*)"[^>]*data-hid="' + [regex]::Escape($e) + '"')
        if (-not $cell.Success) {
            # The pad key states its style before its data-hid; try the other order.
            $cell = [regex]::Match($hText, '<div class="([^"]*)"[^>]*\s(?:style)="[^"]*"\s*data-hid="' + [regex]::Escape($e) + '"')
        }
        if (-not $cell.Success)                 { $hideBad += "the hidden entry '$e' is not in the page at all - the lightbox could never put it back" }
        elseif ($cell.Groups[1].Value -notmatch '\bhid\b') { $hideBad += "the entry '$e' was read back but not marked hidden" }
    }
    if ($hText -notmatch 'id="cHid"[^>]*>2 hidden<') { $hideBad += 'the count line does not say how many entries are hidden' }
    if ($hText -notmatch 'id="lb"')                  { $hideBad += 'there is no hidden-entry list, so unhiding would need the file edited by hand' }
    # HIDDEN MEANS HIDDEN IN BOTH OUTPUTS. A row taken off the sheet coming back
    # in the copy pasted into a chat would make the control a lie half the time.
    $hMd = Get-Content -LiteralPath $hideMd -Raw
    $rowAction = ($rowHid -split '\|')[1].Trim()
    if ($hMd -match ('(?m)^\|[^|]*\|\s*' + [regex]::Escape($rowAction) + '\s*\|')) {
        $hideBad += "the hidden row '$rowAction' is still in the markdown"
    }

    # 4. REVERSIBLE, WITH NO FILE OPENED. `-Hide @()` is what the page's own
    # unhide control produces once everything is put back - the set is
    # authoritative, so a shorter list is an instruction to un-hide.
    $null   = Get-AllOutput { & $sheetTool -GameRoot $hk -Out $hideHtml -MouseProfileRoot $cueRoot -WikiBundle $prefBundle -Hide @() }
    $pref2  = Get-Content -LiteralPath $prefFile -Raw
    $hText2 = Get-Content -LiteralPath $hideHtml -Raw
    if ($pref2 -match [regex]::Escape($padHid))  { $hideBad += 'unhiding everything left an entry in the article' }
    if ($hText2 -match 'data-hid="[^"]*"[^>]*>' -and $hText2 -match 'class="[^"]*\bhid\b[^"]*"[^>]*data-hid') {
        $hideBad += 'an entry is still marked hidden after -Hide @()'
    }
    # The prose a person wrote around the block is not collateral damage.
    if ($pref2 -notmatch '(?m)^type:\s*\S') { $hideBad += 'rewriting the block destroyed the article around it' }
}
if ($hideBad) { Bad 'hiding: the hidden set survives a regeneration through the wiki bundle' (($hideBad | Where-Object { $_ }) -join "`n") }
else          { Ok  'hiding: the hidden set survives a regeneration through the wiki bundle' }

# DEGRADING IS THE NORMAL CASE HERE TOO. Nobody has hidden anything on a first
# run, most bundles have no preferences article, and a hand-edited one can be
# empty or wrong. Every one of those is a sheet with nothing hidden - never an
# error, and never a guess at what a broken line meant, because losing one entry
# is recoverable and hiding the wrong row is not: nobody goes looking for a row
# they never noticed vanishing.
$prefDegrade = @()
foreach ($case in @(
        @{ n = 'no preferences article at all'; body = $null }
        @{ n = 'an article with an empty block'; body = "---`ntype: Preference`n---`n`n``````sheet-hidden`n``````" }
        @{ n = 'an article with no block in it'; body = "---`ntype: Preference`n---`n`nnothing here." }
        @{ n = 'a block of unparseable lines';   body = "---`ntype: Preference`n---`n`n``````sheet-hidden`nthis is not an entry`n# a comment`n``````" })) {
    $b = Join-Path $sandbox ('pref-' + ($case.n -replace '\W', ''))
    New-Item -ItemType Directory -Path $b -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $geoRoot 'devices.md') -Destination $b -Force
    if ($case.body) { Set-Content -LiteralPath (Join-Path $b 'sheet-preferences.md') -Value $case.body }
    $o = Join-Path $sandbox ('pref-' + ($case.n -replace '\W', '') + '.html')
    try {
        $null = Get-AllOutput { & $sheetTool -GameRoot $hk -Out $o -MouseProfileRoot $cueRoot -WikiBundle $b }
        $t = Get-Content -LiteralPath $o -Raw
        if ($t -match 'class="[^"]*\bhid\b[^"]*"[^>]*data-hid') { $prefDegrade += "$($case.n): something was hidden anyway" }
        if ($t -notmatch 'id="cAssigned">\d+<')                 { $prefDegrade += "$($case.n): the sheet did not render its count line" }
    } catch {
        $prefDegrade += "$($case.n): THREW '$($_.Exception.Message)' instead of rendering a sheet with nothing hidden"
    }
}
if ($prefDegrade) { Bad 'hiding: a missing, empty or unparseable preferences article hides nothing, and never errors' ($prefDegrade -join "`n") }
else              { Ok  'hiding: a missing, empty or unparseable preferences article hides nothing, and never errors' }

# ------------------------------------------------------ one key, one identity
#
# FOUR VOCABULARIES NAME THE SAME KEY, and every store uses a different one:
# `IK_Period` in the engine's xml, `Period` on a base-game row, `.` on a mod
# row, `PeriodAndBiggerThan` in iCUE. Comparing the strings answers a question
# about spelling while appearing to answer one about keys.
#
# That is not cosmetic. `-CheckKey` is THE GATE - "is this key safe to bind?" -
# and a string comparison made it wrong in both directions at once: `-CheckKey .`
# saw no base-game claim, `-CheckKey Period` saw no mod claim, and the two
# contradicted each other while each looked authoritative. A gate that reports a
# taken key as free is worse than no gate, because somebody then binds over
# quickload and cannot tell the tool responded from the game doing its own thing.
#
# So the identity function is tested directly, and then through the gate, in both
# vocabularies, against claims that really live in different stores.

. (Join-Path $Root 'skills\cyberwise-hotkeys\tools\KeyIdentity.ps1')

# Every line ends in a comma on purpose. A pair on a line of its own, with no
# comma joining it to the list, is its own statement - PowerShell enumerates it
# into the outer array and the pair arrives as two loose strings, which then
# "fail" as a comparison of 'N' against 'u'. The pair-shape guard below catches
# that immediately rather than at the point of confusion.
$kiSame = @(
    @('.',            'Period'),               @('.',           'IK_Period'),
    @('Period',       'PeriodAndBiggerThan'),  @('IK_Period',   'PeriodAndBiggerThan'),
    @('MiddleMouse',  'Middle Click'),         @('Middle Click','Mouse3'),
    @('MiddleMouse',  'Middle Mouse'),         @('IK_MiddleMouse', 'Middle Click'),
    @('GraveAccent',  '`'),                    @('`',           'GraveAccentAndTilde'),
    @('IK_Tilde',     'GraveAccent'),          @('Tilde',       'GraveAccentAndTilde'),
    @('LBracket',     '['),                    @('[',           'BracketLeft'),
    @('RBracket',     ']'),                    @(']',           'BracketRight'),
    @('Minus',        '-'),                    @('-',           'MinusAndUnderscore'),
    @('Equals',       '='),                    @('=',           'EqualsAndPlus'),
    @('Numpad5',      'Num 5'),                @('Num 5',       'Keypad5'),
    @('KeypadPlus',   'Num +'),                @('Num +',       'Numpad+'),
    @('NumpadMinus',  'Num -'),                @('Caps Lock',   'CapsLock'),
    @('Escape',       'Esc'),                  @('LControl',    'L Ctrl')
)
# The other half of the contract, and the reason a translation table is
# dangerous: folding must never merge two keys that are genuinely different.
$kiDiff = @(
    @('.', ','),            @('[', ']'),        @('Minus', 'Equals'),
    @('Num 5', '5'),        @('Num +', '+'),
    @('LShift', 'RShift'),  @('Mouse4', 'Mouse5'),
    @('MiddleMouse', 'LeftMouse'),              @('Pad_A_CROSS', 'A'),
    @('PeriodAndBiggerThan', 'CommaAndLessThan')
)
$kiBad = @(
    # If a pair ever arrives flattened, say so instead of comparing letters.
    foreach ($p in ($kiSame + $kiDiff)) {
        if (@($p).Count -ne 2) { "a key pair in this test is not a pair: '$($p -join "', '")'" }
    }
    foreach ($p in $kiSame) {
        $a = Get-KeyIdentity $p[0]; $b = Get-KeyIdentity $p[1]
        if ($a -ne $b) { "'$($p[0])' and '$($p[1])' are the same key, but folded to '$a' and '$b'" }
    }
    foreach ($p in $kiDiff) {
        $a = Get-KeyIdentity $p[0]; $b = Get-KeyIdentity $p[1]
        if ($a -eq $b) { "'$($p[0])' and '$($p[1])' are DIFFERENT keys, but both folded to '$a'" }
    }
    # A name the table has never seen must survive as itself. Dropping it, or
    # guessing at it from its spelling, reintroduces the whole bug: the key then
    # claims nothing and reads as free.
    if (-not (Get-KeyIdentity 'SomeKeyIcueInvented')) { 'an unknown key name folded to nothing at all' }
    if ((Get-KeyIdentity 'SomeKeyIcueInvented') -ne (Get-KeyIdentity 'somekeyicueinvented')) {
        'an unknown key name is not even equal to itself in another case'
    }
    if ((Get-KeyIdentity 'SomeKeyIcueInvented') -eq (Get-KeyIdentity 'AnotherInventedKey')) {
        'two different unknown key names collided'
    }
    if ((Get-KeyIdentity '') -ne '' -or (Get-KeyIdentity $null) -ne '') { 'an empty key did not fold to empty' }
    # One row can claim several keys: two <button> entries render as `F1 / 1`,
    # and a gate that reads that as one exotic key finds neither of them.
    $set = @(Get-KeyIdentitySet 'F1 / 1')
    if ($set -notcontains 'f1' -or $set -notcontains '1') {
        "'F1 / 1' claims both keys, but the set was: $($set -join ', ')"
    }
)
if ($kiBad) { Bad 'hotkeys: key identity is vocabulary-agnostic, and does not merge different keys' (($kiBad | Where-Object { $_ }) -join "`n") }
else        { Ok  'hotkeys: key identity is vocabulary-agnostic, and does not merge different keys' }

# --- and now through the gate, which is where it actually mattered -----------
#
# The fixture puts the two claims on a key in DIFFERENT STORES and in different
# vocabularies: the base game claims IK_Period and IK_MiddleMouse (harvested as
# `Period` / `MiddleMouse`), while a CET mod claims the same two keys and is
# harvested prettified (`.` / `Middle Click`). Every spelling of the question
# must find every claimant, and all spellings must agree.

$gate = New-FixtureGame -Name 'hotkeys-gate' -Archives @() -NoModlist
New-Item -ItemType Directory -Path (Join-Path $gate 'r6\config') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $gate 'bin\x64\plugins\cyber_engine_tweaks\mods\InteractiveAccessories') -Force | Out-Null

Set-Content -LiteralPath (Join-Path $gate 'r6\config\inputUserMappings.xml') @'
<?xml version="1.0" encoding="UTF-8"?>
<bindings>
  <mapping name="LeanRight_Button" type="Button">
    <button id="IK_Period" overridableUI="leanRight"/>
  </mapping>
  <mapping name="CombatGadget_Button" type="Button">
    <button id="IK_MiddleMouse" overridableUI="combatGadget"/>
  </mapping>
</bindings>
'@

# A CET hotkey, stored as a packed VK code. 190 is OEM_PERIOD, so this row is
# harvested as '.' - the same key the base game called `Period`.
$vkDot = [long]190 -shl 48
Set-Content -LiteralPath (Join-Path $gate 'bin\x64\plugins\cyber_engine_tweaks\bindings.json') @"
{ "AdvancedControl": { "lean_right": "$vkDot" } }
"@

# And the fifth store - a CET mod keeping its own config, in IK_ names, which
# come out prettified as 'Middle Click'.
Set-Content -LiteralPath (Join-Path $gate 'bin\x64\plugins\cyber_engine_tweaks\mods\InteractiveAccessories\config.json') @'
{ "ToggleKey": "IK_MiddleMouse" }
'@

function Get-GateAnswer {
    param([string] $Spelling)
    $o = Get-AllOutput { & $hkTool -GameRoot $gate -CheckKey $Spelling }
    # The claimant lines are '  <mod>  <action>'; the line under each is the
    # store, indented further. Compare claimants, not the whole report, because
    # the report deliberately names the spelling each store used.
    $claims = @($o -split "`r?`n" | Where-Object { $_ -match '^\s{2}\S' } | ForEach-Object { $_.Trim() } | Sort-Object)
    return [pscustomobject]@{ Out = $o; Code = $LASTEXITCODE; Claims = ($claims -join ' ; ') }
}

$gateBad = @()
foreach ($group in @(
        @{ Spellings = @('.', 'Period', 'IK_Period', 'PeriodAndBiggerThan')
           Must      = @('Cyberpunk 2077', 'Advanced Control') }
        @{ Spellings = @('MiddleMouse', 'Middle Click', 'IK_MiddleMouse', 'Mouse3')
           Must      = @('Cyberpunk 2077', 'Interactive Accessories') })) {
    $answers = @($group.Spellings | ForEach-Object { $a = Get-GateAnswer $_; $a | Add-Member Spelling $_ -PassThru })
    foreach ($a in $answers) {
        if ($a.Code -eq 0) { $gateBad += "-CheckKey '$($a.Spelling)' reported a CLAIMED key as free" ; continue }
        foreach ($m in $group.Must) {
            if ($a.Out -notmatch [regex]::Escape($m)) {
                $gateBad += "-CheckKey '$($a.Spelling)' missed the claim held by $m"
            }
        }
    }
    # The failure that made this worth fixing was not "one answer is wrong" but
    # "the two answers disagree", which leaves no way to tell which to believe.
    $distinct = @($answers | ForEach-Object { $_.Claims } | Select-Object -Unique)
    if ($distinct.Count -gt 1) {
        $gateBad += ("the spellings $($group.Spellings -join ' / ') do not agree with each other: " +
                     (($answers | ForEach-Object { "'$($_.Spelling)' -> [$($_.Claims)]" }) -join ' vs '))
    }
}
# And the negative through the gate: a key nothing claims must still come back
# free, in either vocabulary. A fold that swallowed every punctuation key into
# one token would pass every test above and fail this one.
foreach ($free in ',', 'CommaAndLessThan', 'Comma') {
    $a = Get-GateAnswer $free
    if ($a.Code -ne 0) { $gateBad += "-CheckKey '$free' claims the key is taken - '.' and ',' have been merged" }
}
if ($gateBad) { Bad 'hotkeys: the gate finds every claimant whichever vocabulary asks' (($gateBad | Select-Object -Unique) -join "`n") }
else          { Ok  'hotkeys: the gate finds every claimant whichever vocabulary asks' }

# ============================================================== readiness ====
#
# The value of this tool is one distinction: problems LAUNCHING FIXES versus
# problems it does not. Get that backwards and it is worse than no tool - either
# it nags about something the next launch resolves, or it stays quiet about mods
# that will lose every conflict forever.
#
# The trap it already fell into: a hardlinking manager deploys by making a second
# name for the staging inode, so a deployed .reds keeps the mod AUTHOR'S
# timestamp. Comparing only *.reds mtimes said "everything predates the bundle"
# for ten mods deployed the day before.

$readyTool = Join-Path $Root 'skills\cyberwise\tools\Test-InstallReady.ps1'
$rdyGame = Join-Path $sandbox 'readygame'
New-Item -ItemType Directory -Path (Join-Path $rdyGame 'bin\x64') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $rdyGame 'bin\x64\Cyberpunk2077.exe') 'stub' -NoNewline
New-Item -ItemType Directory -Path (Join-Path $rdyGame 'archive\pc\mod') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $rdyGame 'r6\logs') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $rdyGame 'r6\cache\modded') -Force | Out-Null

# An archive with no modlist entry sorts last and loses every contest, and no
# launch changes that.
Set-Content -LiteralPath (Join-Path $rdyGame 'archive\pc\mod\listed.archive') 'x' -NoNewline
Set-Content -LiteralPath (Join-Path $rdyGame 'archive\pc\mod\forgotten.archive') 'x' -NoNewline
Set-Content -LiteralPath (Join-Path $rdyGame 'archive\pc\mod\modlist.txt') "listed.archive`ngone.archive`n" -NoNewline

$rdyOut = Get-AllOutput { & $readyTool -GameRoot $rdyGame }
$problems = @(
    if ($rdyOut -notmatch 'NOT READY')                   { 'an unlisted archive did not make the install "not ready"' }
    if ($rdyOut -notmatch 'forgotten\.archive')          { 'the unlisted archive was not named' }
    if ($rdyOut -notmatch 'LAUNCHING WILL NOT FIX')      { 'it did not separate what launching cannot fix' }
    # A stale line is normal - it holds the slot of a mod disabled on purpose -
    # so it must not be dressed up as a problem.
    if ($rdyOut -match '(?m)^\s+stale entries.*\n?.*LAUNCHING WILL NOT FIX') { 'a stale modlist line was treated as an action item' }
)
if ($problems) { Bad 'readiness: an unlisted archive is reported as launching-will-not-fix' ($problems -join "`n") }
else           { Ok  'readiness: an unlisted archive is reported as launching-will-not-fix' }

# Now the other side: scripts newer than the bundle, which IS fixed by launching.
# The .reds file is deliberately given an OLD timestamp, the way a hardlinked
# deploy leaves it, while the folder carries the deploy time.
$bundlePath = Join-Path $rdyGame 'r6\cache\modded\final.redscripts.modded'
Set-Content -LiteralPath $bundlePath 'bundle' -NoNewline
$builtAt = (Get-Date).AddDays(-2)
(Get-Item -LiteralPath $bundlePath).LastWriteTime = $builtAt
$ns = [uint64]([DateTimeOffset]$builtAt).ToUnixTimeMilliseconds() * 1000000
$tsBytes = New-Object byte[] 16
[Array]::Copy([BitConverter]::GetBytes($ns), $tsBytes, 8)
[IO.File]::WriteAllBytes([IO.Path]::ChangeExtension($bundlePath, '.ts'), $tsBytes)

$log = Join-Path $rdyGame 'r6\logs\redscript_rCURRENT.log'
Set-Content -LiteralPath $log -NoNewline -Value @"
[INFO - $($builtAt.ToString('ddd, dd MMM yyyy HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)) -0400] Compiling files
[INFO - x] Compilation complete
[INFO - x] Output successfully saved to $bundlePath
"@

$modFolder = Join-Path $rdyGame 'r6\scripts\FreshMod'
New-Item -ItemType Directory -Path $modFolder -Force | Out-Null
$redsFile = Join-Path $modFolder 'mod.reds'
Set-Content -LiteralPath $redsFile 'public class Fresh {}' -NoNewline
(Get-Item -LiteralPath $redsFile).LastWriteTime = (Get-Date).AddYears(-3)   # author's date
(Get-Item -LiteralPath $modFolder).LastWriteTime = (Get-Date)               # deploy time

$rdy2 = Get-AllOutput { & $readyTool -GameRoot $rdyGame }
$scriptProblems = @(
    if ($rdy2 -notmatch 'FIXED BY LAUNCHING') { 'a mod deployed after the bundle was not reported as fixed by launching' }
    if ($rdy2 -notmatch 'FreshMod')           { 'the mod was not named - the hardlink timestamp trap' }
)
if ($scriptProblems) { Bad 'readiness: a mod deployed after the bundle is fixed by launching' ($scriptProblems -join "`n") }
else                 { Ok  'readiness: a mod deployed after the bundle is fixed by launching' }

# A failed compile is the highest-value finding in the tool: every .reds mod is
# off, with no sign in game. It must never be filed as self-healing.
Set-Content -LiteralPath $log -NoNewline -Value @"
[INFO - $($builtAt.ToString('ddd, dd MMM yyyy HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)) -0400] Compiling files
[ERROR - x] something went wrong
[INFO - x] Output successfully saved to $bundlePath
"@
$rdy3 = Get-AllOutput { & $readyTool -GameRoot $rdyGame }
if ($rdy3 -match 'EVERY \.reds mod is off') { Ok 'readiness: a failed compile is called out as install-wide' }
else { Bad 'readiness: a failed compile is called out as install-wide' "a compile with no 'Compilation complete' was not escalated:`n$rdy3" }

# ============================================================= collection ====
#
# Comparing an install against a curated collection is only useful if the two
# sides are matched correctly, and the way that fails is silent: a hashtable
# keyed by Int32 and probed with an Int64 - which is what a modId out of JSON
# becomes - matches nothing and reports a perfect ZERO overlap. That reads as a
# finding ("you share none of this list") rather than as the bug it is. It
# happened while writing this tool by hand, and the number was believable.
#
# THE NO-NETWORK RULE APPLIES HERE TOO, which is why the tool takes -FromJson: a
# suite that calls Nexus to test a comparison is not a test suite.

$collTool = Join-Path $Root 'skills\cyberwise-reports\tools\Compare-Collection.ps1'
$collStage = Join-Path $sandbox 'collstaging'
New-Item -ItemType Directory -Path $collStage -Force | Out-Null

# Two of these are Vortex-shaped and carry an id; the third is MO2-shaped and
# carries none, which is the case that makes a comparison unreliable.
foreach ($f in 'Shared Mod-111-1-0-1700000000', 'Other Mod-222-2-1-1700000000', 'HandUnzippedMod') {
    New-Item -ItemType Directory -Path (Join-Path $collStage $f) -Force | Out-Null
}

# A payload shaped exactly like the API's, with modId as a NUMBER - the type
# that broke the first hand-rolled comparison.
$payload = @{
    name = 'Fixture Collection'; summary = 'A stated scope'; revision = 3
    revision_data = @{
        modCount = 3; totalSize = 1073741824
        modFiles = @(
            @{ optional = $false; file = @{ mod = @{ modId = 111; name = 'Shared Mod'; summary = 'already installed'; author = 'a'; category = 'Gameplay'; adult = $false } } }
            @{ optional = $false; file = @{ mod = @{ modId = 999; name = 'Crash Fix For Something'; summary = 'prevents a crash'; author = 'b'; category = 'Utilities'; adult = $false } } }
            @{ optional = $false; file = @{ mod = @{ modId = 998; name = 'Shiny New Outfit'; summary = 'adds an outfit'; author = 'c'; category = 'Appearance'; adult = $false } } }
            # The same mod twice, as a collection genuinely lists it: one file
            # entry for the main download and one for a patch. Counting rows as
            # mods overstates the list.
            @{ optional = $false; file = @{ mod = @{ modId = 999; name = 'Crash Fix For Something'; summary = 'prevents a crash'; author = 'b'; category = 'Utilities'; adult = $false } } }
        )
    }
}
$payloadPath = Join-Path $sandbox 'collection.json'
$payload | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $payloadPath -Encoding UTF8

$collOut = Get-AllOutput { & $collTool -Slug fixture -FromJson $payloadPath -StagingRoot $collStage -Focus all }

$problems = @(
    if ($collOut -notmatch 'shared with you\s*:\s*1')  { 'the mod present in both was not matched - the Int32/Int64 key trap' }
    if ($collOut -notmatch 'missing from you\s*:\s*2') { 'the two absent mods were not both reported missing' }
    if ($collOut -notmatch '3 distinct mods across 4 file entries') { 'file entries were counted as distinct mods' }
    if ($collOut -notmatch 'Crash Fix For Something')  { 'a missing mod was not named' }
)
if ($problems) { Bad 'collection: an install is matched against a collection by mod id' ($problems -join "`n") }
else           { Ok  'collection: an install is matched against a collection by mod id' }

# The whole reason to run it: surface the FIXES, which are named after the bug
# rather than the feature and are the entries nobody finds by browsing.
$focusOut = Get-AllOutput { & $collTool -Slug fixture -FromJson $payloadPath -StagingRoot $collStage -Focus stability }
$focusProblems = @(
    if ($focusOut -notmatch 'Crash Fix For Something') { 'the stability filter dropped a crash fix' }
    if ($focusOut -match 'Shiny New Outfit')           { 'the stability filter kept a cosmetic mod' }
)
if ($focusProblems) { Bad 'collection: the stability focus keeps fixes and drops features' ($focusProblems -join "`n") }
else                { Ok  'collection: the stability focus keeps fixes and drops features' }

# An install whose folders carry no Nexus id cannot be compared, and saying
# nothing is missing would be the wrong answer rather than a quiet one.
$blindStage = Join-Path $sandbox 'blindstaging'
New-Item -ItemType Directory -Path (Join-Path $blindStage 'JustAFolder') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $blindStage 'AnotherFolder') -Force | Out-Null
$blindOut = Get-AllOutput { & $collTool -Slug fixture -FromJson $payloadPath -StagingRoot $blindStage -Focus all }
if ($blindOut -match 'WARNING: fewer than half') { Ok 'collection: an install with no ids warns instead of reporting everything missing' }
else { Bad 'collection: an install with no ids warns instead of reporting everything missing' "no warning for a staging root with no Nexus ids:`n$blindOut" }

# -FromJson must make no network call at all - that is what makes it testable,
# and a fallback that reached for a key anyway would defeat it.
if ($collOut -notmatch 'No Nexus API key') { Ok 'collection: -FromJson needs no API key' }
else { Bad 'collection: -FromJson needs no API key' 'it demanded a key despite being handed a payload' }

# ============================================================== collisions ====
#
# The collision scan is the most consequential thing in this repo - it decides
# whether a mod is reported as doing nothing - and until now it had NO test,
# because the fixtures write stub .archive files that are not RDAR and the
# reader correctly refuses them. So the scan was only ever exercised against one
# real install, where you cannot construct the case you want to check.
#
# A minimal RDAR writer fixes that. The index is the only part the reader looks
# at: file bodies are Oodle-compressed and irrelevant, so a valid header plus an
# index of 56-byte entries whose first 8 bytes are the name hash is a complete
# fixture.

function New-FixtureArchive {
    param([string] $Path, [UInt64[]] $Hashes)

    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)
    $bw.Write([Text.Encoding]::ASCII.GetBytes('RDAR'))   # magic
    $bw.Write([uint32]12)                                # version
    # The header is 4+4+8+4 = 20 bytes, so the index starts at 20. An earlier
    # draft said 24, which made the reader seek four bytes into the index and
    # take the entry count from the wrong field - a fixture that parses as
    # garbage rather than failing.
    $bw.Write([uint64]20)                                # indexPosition
    $bw.Write([uint32]0)                                 # indexSize, unread
    $bw.Write([uint32]8); $bw.Write([uint32]0); $bw.Write([uint64]0)
    $bw.Write([uint32]$Hashes.Count)
    $bw.Write([uint32]0); $bw.Write([uint32]0)
    foreach ($h in $Hashes) {
        $entry = New-Object byte[] 56
        [Array]::Copy([BitConverter]::GetBytes([uint64]$h), $entry, 8)
        $bw.Write($entry)
    }
    $bw.Flush()
    [IO.File]::WriteAllBytes($Path, $ms.ToArray())
    $bw.Dispose(); $ms.Dispose()
}

$repairTool = Join-Path $Root 'skills\cyberwise-conflicts\tools\Repair-LoadOrder.ps1'
$colGame = Join-Path $sandbox 'collisions'
$colMod  = Join-Path $colGame 'archive\pc\mod'
New-Item -ItemType Directory -Path (Join-Path $colGame 'bin\x64') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $colGame 'bin\x64\Cyberpunk2077.exe') 'stub' -NoNewline
New-Item -ItemType Directory -Path $colMod -Force | Out-Null

# winner holds 1,2,3; loser holds 2,3 and is listed AFTER it, so every file it
# carries is owned by something earlier: inert, which is the failure this whole
# scan exists to catch.
New-FixtureArchive -Path (Join-Path $colMod 'winner.archive') -Hashes @([uint64]1, [uint64]2, [uint64]3)
New-FixtureArchive -Path (Join-Path $colMod 'loser.archive')  -Hashes @([uint64]2, [uint64]3)
New-FixtureArchive -Path (Join-Path $colMod 'solo.archive')   -Hashes @([uint64]9)
Set-Content -LiteralPath (Join-Path $colMod 'modlist.txt') "winner.archive`nloser.archive`nsolo.archive`n" -NoNewline

$colOut = Get-AllOutput { & $repairTool -ModDir $colMod }
$problems = @(
    if ($colOut -notmatch 'INERT: loser\.archive')  { 'an archive whose every file is owned earlier was not reported as inert' }
    if ($colOut -match 'INERT: winner\.archive')    { 'the archive that wins its files was called inert' }
    if ($colOut -match 'INERT: solo\.archive')      { 'an archive contesting nothing was called inert' }
)
if ($problems) { Bad 'collisions: an archive owned entirely by earlier ones is inert' ($problems -join "`n") }
else           { Ok  'collisions: an archive owned entirely by earlier ones is inert' }

# REDmod archives live under mods\<name>\archives and are ordered by REDmod
# deploy, not by modlist.txt. Leaving them out was an UNSTATED boundary: a report
# saying "no unexplained inert archives" described one directory while another
# sat outside its view, and a REDmod can win or lose a file without appearing.
$rmPath = Join-Path (Join-Path (Join-Path (Join-Path $colGame 'mods') 'SomeRedmod') 'archives') 'rm.archive'
New-FixtureArchive -Path $rmPath -Hashes @([uint64]3, [uint64]77)
$rmOut = Get-AllOutput { & $repairTool -ModDir $colMod }
$rmProblems = @(
    if ($rmOut -notmatch 'claimed by BOTH')               { 'a file held by both a loose archive and a REDmod was not reported' }
    if ($rmOut -notmatch 'redmod:SomeRedmod/rm\.archive') { 'the REDmod side was not named' }
)
if ($rmProblems) { Bad 'collisions: a file contested across both domains is reported' ($rmProblems -join "`n") }
else             { Ok  'collisions: a file contested across both domains is reported' }

# ...and it must not RANK them. modlist.txt orders only the loose side, so
# declaring a winner across domains would be a guess wearing a verdict.
if ($rmOut -match 'INERT: redmod:') {
    Bad 'collisions: a cross-domain contest is not ranked as a loss' 'a REDmod archive was declared inert against a list that does not order it'
} else {
    Ok  'collisions: a cross-domain contest is not ranked as a loss'
}

$skipOut = Get-AllOutput { & $repairTool -ModDir $colMod -SkipRedmod }
if ($skipOut -notmatch 'claimed by BOTH') { Ok 'collisions: -SkipRedmod leaves REDmod archives out' }
else { Bad 'collisions: -SkipRedmod leaves REDmod archives out' 'REDmod archives were scanned anyway' }



# ======================================================= recommendations ====
#
# Two failures, opposite in shape, and this skill is the line between them:
# staying silent when someone cannot do what they asked (a prerequisite), and
# speaking when they told you not to (a recommendation). Both look like
# politeness from the inside.

$capTool  = Join-Path $Root 'skills\cyberwise-recommends\tools\Test-Capabilities.ps1'
$prefTool = Join-Path $Root 'skills\cyberwise-recommends\tools\ModPreference.ps1'

$recGame = Join-Path $sandbox 'recgame'
New-Item -ItemType Directory -Path (Join-Path $recGame 'bin\x64') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $recGame 'bin\x64\Cyberpunk2077.exe') 'stub' -NoNewline

# Nothing installed: the capability is blocked, and the DEPENDENCY is named too.
# "Install ACU" is useless advice to somebody who has no CET, and a gate that
# names only the leaf sends them in a circle.
# Assert the MISSING LIST, not the printed prose. The first version of this test
# matched the text 'Cyber Engine Tweaks' - which the human output prints from the
# ACU row's own Needs field, by a different path, whether or not the dependency
# was ever added to the list. Deleting the line that adds it left every test
# green. The mutation harness is the only reason that was ever noticed.
$bare = Get-AllOutput { & $capTool -GameRoot $recGame -For presets -Json }
$bareCode = $LASTEXITCODE
$bareJson = try { ($bare -join "`n") | ConvertFrom-Json } catch { $null }
$bareMissing = @($bareJson.Missing)
$bareProblems = @(
    if ($bareCode -eq 0)                                          { 'a capability with nothing installed reported as available' }
    if ($null -eq $bareJson)                                      { 'the -Json output did not parse' }
    if ($bareJson.Satisfied)                                      { 'an install with nothing on it reported the capability satisfied' }
    if ($bareMissing -notcontains 'Appearance Change Unlocker')   { 'the missing mod was absent from the missing list' }
    if ($bareMissing -notcontains 'Cyber Engine Tweaks')          { 'the unmet dependency was absent from the missing list' }
)
if ($bareProblems) { Bad 'recommends: a blocked capability names the whole chain' ($bareProblems -join "`n") }
else               { Ok  'recommends: a blocked capability names the whole chain' }

# Installed: exit 0, and nothing to say. A tool that always finds something to
# recommend is the thing this skill was written to avoid.
New-Item -ItemType Directory -Force -Path (Join-Path $recGame 'bin\x64\plugins\cyber_engine_tweaks\mods\AppearanceChangeUnlocker') | Out-Null
Set-Content -LiteralPath (Join-Path $recGame 'bin\x64\plugins\cyber_engine_tweaks.asi') 'stub' -NoNewline
$null = Get-AllOutput { & $capTool -GameRoot $recGame -For presets }
if ($LASTEXITCODE -eq 0) { Ok 'recommends: a satisfied capability is silent' }
else { Bad 'recommends: a satisfied capability is silent' 'an installed capability still reported as blocked' }

# THE PROBE TEST. The first version of this tool looked for Mod Settings under
# CET mods; it lives in red4ext\plugins. That single wrong path produced a false
# ABSENT on the first real install it saw - a recommendation to install something
# already installed, which is the exact annoyance the skill exists to prevent.
# So: every probe path must be one this family says mods actually live at.
$capJson = (Get-AllOutput { & $capTool -GameRoot $recGame -Json }) -join "`n"
$known = 'bin\x64\plugins', 'red4ext\plugins', 'r6\scripts', 'archive\pc\mod', 'mods\', 'r6\tweaks'
$badProbe = @()
foreach ($m in [regex]::Matches($capJson, '"([A-Za-z0-9_\\ .-]+(?:\\[A-Za-z0-9_ .-]+)+)"')) {
    $v = $m.Groups[1].Value -replace '\\\\', '\'
    if ($v -match '^(bin|red4ext|r6|archive|mods)\\') {
        if (-not ($known | Where-Object { $v.StartsWith($_) })) { $badProbe += $v }
    }
}
if ($badProbe) { Bad 'recommends: every probe path is a real mod location' (($badProbe | Sort-Object -Unique) -join "`n") }
else           { Ok  'recommends: every probe path is a real mod location' }

# --- the preference store ---------------------------------------------------
. $prefTool
$prefRoot = Join-Path $sandbox 'recprefs'

# Default is on, and a MISSING file is not an error - the common case must not be
# the broken one.
if ((Test-RecommendAllowed -Item 'ACU' -RecordsRoot $prefRoot)) { Ok 'recommends: with no preferences file, recommending is allowed' }
else { Bad 'recommends: with no preferences file, recommending is allowed' 'a missing file blocked recommendations' }

$null = Register-Decline -Item 'ACU' -Reason 'test' -RecordsRoot $prefRoot
$declineProblems = @(
    if (Test-RecommendAllowed -Item 'ACU' -RecordsRoot $prefRoot)      { 'a declined item was still allowed' }
    if (-not (Test-RecommendAllowed -Item 'AMM' -RecordsRoot $prefRoot)) { 'declining one item silenced a different one' }
)
if ($declineProblems) { Bad 'recommends: a decline binds to one item and persists' ($declineProblems -join "`n") }
else                  { Ok  'recommends: a decline binds to one item and persists' }

# Saying no twice must not produce two entries or move the original date.
$firstOn = (Get-CwPreferences -RecordsRoot $prefRoot).declined[0].on
$null = Register-Decline -Item 'ACU' -Reason 'again' -On '2099-01-01' -RecordsRoot $prefRoot
$after = Get-CwPreferences -RecordsRoot $prefRoot
$dupProblems = @(
    if (@($after.declined | Where-Object { $_.mod -eq 'ACU' }).Count -ne 1) { 'declining twice created a duplicate entry' }
    if (($after.declined | Where-Object { $_.mod -eq 'ACU' }).on -ne $firstOn) { 'declining again moved the original date' }
)
if ($dupProblems) { Bad 'recommends: declining twice is idempotent' ($dupProblems -join "`n") }
else              { Ok  'recommends: declining twice is idempotent' }

$null = Set-RecommendMode -Mode off -RecordsRoot $prefRoot
if (-not (Test-RecommendAllowed -Item 'AMM' -RecordsRoot $prefRoot)) { Ok 'recommends: "never again" silences everything' }
else { Bad 'recommends: "never again" silences everything' 'mode off still allowed a recommendation' }

# FAIL CLOSED. A corrupt preferences file must never silently re-enable something
# the user switched off - the failure would be invisible and would look exactly
# like the tool working.
Set-Content -LiteralPath (Join-Path $prefRoot 'preferences.json') '{ this is not json' -NoNewline
$corrupt = Test-RecommendAllowed -Item 'AMM' -RecordsRoot $prefRoot -WarningAction SilentlyContinue
if (-not $corrupt) { Ok 'recommends: an unreadable preferences file fails closed' }
else { Bad 'recommends: an unreadable preferences file fails closed' 'a corrupt file re-enabled recommendations' }

# ============================================== netsec gap waypoints ======
#
# Both bugs this tool shipped with FAILED SILENTLY, which is why it is tested
# against intent rather than against its own implementation:
#
#   -notlike '*[NetSec] GAP*' found zero hits in a log holding hundreds. In a
#   wildcard pattern [NetSec] is a character class, so the test quietly asked a
#   different question and answered it correctly.
#
#   The Steam library unescape was a no-op, so paths came out with doubled
#   separators - and still worked, because Windows tolerates them.
#
# The contract is: GAP lines in, waypoints out, and NOTHING that was already in
# locations.lua is lost. That last one is the promise made to AMM, which owns
# that file, and it is the only one whose breakage would cost somebody data.

$gapTool = Join-Path $Root 'skills\cyberwise-netsec\tools\New-GapWaypoints.ps1'
$gapDir  = Join-Path $sandbox 'netsec'
$gapGame = Join-Path $gapDir 'game'
$gapCet  = Join-Path $gapGame 'bin\x64\plugins\cyber_engine_tweaks'
$gapMon  = Join-Path $gapCet 'mods\cetmonkey'
New-Item -ItemType Directory -Force -Path $gapMon | Out-Null

# Two tight clusters and one lone hit, written the way NetSec writes them -
# timestamp, thread id, then the tag.
$gapLog = Join-Path $gapCet 'scripting.log'
$gapLines = @()
foreach ($i in 1..6) { $gapLines += "[2026-08-29 12:00:0$i UTC-04:00] [1234] [NetSec] GAP device no-access-point at=-1000.$i,2000.$i,10.0" }
foreach ($i in 1..4) { $gapLines += "[2026-08-29 12:01:0$i UTC-04:00] [1234] [NetSec] GAP people no-network at=-3000.$i,4000.$i,20.0" }
$gapLines += "[2026-08-29 12:02:00 UTC-04:00] [1234] [NetSec] GAP device no-access-point at=-9000.0,9000.0,90.0"
$gapLines += "[2026-08-29 12:02:01 UTC-04:00] [1234] [NetSec] LOCKED device reason=UNBREACHED ring=0 at=-1.0,1.0,1.0"
Set-Content -LiteralPath $gapLog -Value $gapLines -Encoding UTF8

# A pre-existing list, as AMM would have generated it.
$gapLoc = Join-Path $gapMon 'locations.lua'
Set-Content -LiteralPath $gapLoc -Encoding UTF8 -Value @(
    '-- locations.lua -- generated from AMM''s User\Locations folder.',
    'return {',
    '  {name="BL FT Big Rock", x=4346.65, y=-718.13, z=147.98, w=1, yaw=-179.9},',
    '  {name="Someone Elses Spot", x=1.0, y=2.0, z=3.0, w=1, yaw=0},',
    '}')

& $gapTool -GameRoot $gapGame -LocationsPath $gapLoc -Write 2>&1 | Out-Null
$gapText = Get-Content -LiteralPath $gapLoc -Raw

# ASSERTED ON THE ARTEFACT, NOT ON THE TOOL'S CHATTER. The first version of this
# matched "GAP lines found: 11" in captured output, which can never work: that
# line goes out through Write-Host, and Write-Host does not flow into the
# pipeline. The test failed while the tool was completely correct - a test that
# fails for a reason unrelated to the behaviour it names is worse than none.
#
# The parse is proved by a coordinate from the log surviving into the file. If
# the bracketed-tag match ever silently stops matching again, no row carries
# -1000.3 and this fails for the right reason.
if ($gapText -match 'NETSEC-GAP[^"]*",\s*x=-1000\.3') { Ok 'netsec: GAP lines are parsed, and a [bracketed] tag does not silently match nothing' }
else { Bad 'netsec: GAP lines are parsed, and a [bracketed] tag does not silently match nothing' 'no waypoint carries a coordinate from the log' }

# LOCKED is the mechanic working and must never be read as a hole.
if ($gapText -notmatch '(?m)-1\.0.*1\.0.*1\.0') { Ok 'netsec: a LOCKED line is not mistaken for a gap' }
else { Bad 'netsec: a LOCKED line is not mistaken for a gap' 'the LOCKED coordinate became a waypoint' }

# Six hits within a metre of each other are one place, not six.
$gapRows = ([regex]'name="NETSEC-GAP').Matches($gapText).Count
if ($gapRows -eq 2) { Ok 'netsec: nearby hits collapse into one waypoint each, and singletons are dropped' }
else { Bad 'netsec: nearby hits collapse into one waypoint each, and singletons are dropped' "expected 2 generated rows, got $gapRows" }

# THE ONE THAT WOULD COST DATA.
if ($gapText -match 'BL FT Big Rock' -and $gapText -match 'Someone Elses Spot') { Ok 'netsec: rows AMM owns survive the merge' }
else { Bad 'netsec: rows AMM owns survive the merge' 'a pre-existing location was lost' }

# Running twice must not stack duplicates.
& $gapTool -GameRoot $gapGame -LocationsPath $gapLoc -Write 2>&1 | Out-Null
$gapAgain = ([regex]'name="NETSEC-GAP').Matches((Get-Content -LiteralPath $gapLoc -Raw)).Count
if ($gapAgain -eq 2) { Ok 'netsec: a second run replaces its own rows instead of stacking them' }
else { Bad 'netsec: a second run replaces its own rows instead of stacking them' "expected 2 after re-run, got $gapAgain" }

# Without -Write it is a report and nothing else.
$gapBefore = Get-Content -LiteralPath $gapLoc -Raw
& $gapTool -GameRoot $gapGame -LocationsPath $gapLoc 2>&1 | Out-Null
if ((Get-Content -LiteralPath $gapLoc -Raw) -eq $gapBefore) { Ok 'netsec: without -Write nothing is written' }
else { Bad 'netsec: without -Write nothing is written' 'the file changed without -Write' }


# ========================================================== tool index ====
#
# The family ships 30 tools across 11 skills, and the failure that matters is
# not a broken one - it is a FORGOTTEN one. A preset decoder was proposed and
# half-designed on 2026-08-22 while `Decode-Preset.ps1` sat in the tree with the
# exact mode being asked for. A second copy of a tool splits its tests and
# whoever comes next finds whichever they find first.
#
# The index in cyberwise/SKILL.md is the fix, and this test is what keeps it
# true. A hand-kept index is right the day it is written and quietly wrong
# afterwards - worse than none, because an index gets trusted.

$indexTool = Join-Path $Root 'skills\cyberwise\tools\Get-ToolIndex.ps1'
$idxOut = Get-AllOutput { & $indexTool -Root $Root -Check }
if ($LASTEXITCODE -eq 0) { Ok 'tool index: SKILL.md lists every tool on disk' }
else { Bad 'tool index: SKILL.md lists every tool on disk' "the index has drifted:`n$idxOut" }

# The check is worthless if it cannot see a tool arriving. Plant one, confirm it
# is reported missing by NAME, and take it away again.
$plantDir = Join-Path $Root 'skills\cyberwise-hotkeys\tools'
$plant    = Join-Path $plantDir 'Test-PlantedTool.ps1'
Set-Content -LiteralPath $plant -Value '# Test-PlantedTool.ps1 -- a tool planted by the test suite.' -NoNewline
try {
    $plantOut = Get-AllOutput { & $indexTool -Root $Root -Check }
    $plantProblems = @(
        if ($LASTEXITCODE -eq 0)                              { 'a new tool absent from the index did not fail the check' }
        if ($plantOut -notmatch 'Test-PlantedTool\.ps1')      { 'the drifting tool was not named in the output' }
    )
    if ($plantProblems) { Bad 'tool index: a tool missing from the index is named' ($plantProblems -join "`n") }
    else                { Ok  'tool index: a tool missing from the index is named' }
} finally {
    Remove-Item -LiteralPath $plant -Force -ErrorAction SilentlyContinue
}

# Every tool must SAY what it is for in its opening lines, or the index carries a
# row that tells the reader nothing and the whole table stops being worth reading.
$noPurpose = @()
foreach ($t in (Get-ChildItem (Join-Path $Root 'skills') -Recurse -Filter *.ps1 -File |
                Where-Object { $_.Directory.Name -eq 'tools' })) {
    $head = (Get-Content -LiteralPath $t.FullName -TotalCount 12) -join "`n"
    if ($head -notmatch '(?m)^\s*\.SYNOPSIS\s*$' -and $head -notmatch '(?m)^#\s*[\w.-]+\.ps1\s+--\s+\S') {
        $noPurpose += $t.Name
    }
}
if ($noPurpose) { Bad 'tool index: every tool states its purpose in its header' ($noPurpose -join ', ') }
else            { Ok  'tool index: every tool states its purpose in its header' }





# ========================================================= crash step zero ==
#
# A relaunch destroys the logs. The snapshot has to grab them BEFORE anyone
# thinks, and it has to say what it grabbed - a preserver that silently skips a
# file leaves you certain you have evidence you do not have.

$snapTool = Join-Path $Root 'skills\cyberwise-crashes\tools\Save-CrashSnapshot.ps1'
$scGame = Join-Path $sandbox 'crashsnap'
foreach ($d in 'r6\logs', 'bin\x64\plugins\cyber_engine_tweaks', 'archive\pc\mod', 'r6\scripts\SomeScriptMod', '_crashwatch') {
    New-Item -ItemType Directory -Path (Join-Path $scGame $d) -Force | Out-Null
}
Set-Content -LiteralPath (Join-Path $scGame 'r6\logs\redscript_rCURRENT.log') 'compile log' -NoNewline
Set-Content -LiteralPath (Join-Path $scGame 'bin\x64\plugins\cyber_engine_tweaks\scripting.log') 'lua log' -NoNewline
Set-Content -LiteralPath (Join-Path $scGame 'archive\pc\mod\Deployed.archive') 'a' -NoNewline
Set-Content -LiteralPath (Join-Path $scGame '_crashwatch\session-20260101-000000.csv') "stamp`n00:00:00" -NoNewline

$scOut = Join-Path $sandbox 'crashsnapout'
$snapText = Get-AllOutput { & $snapTool -GameRoot $scGame -OutRoot $scOut -Note 'near a door' }
$folder = @(Get-ChildItem $scOut -Directory -ErrorAction SilentlyContinue | Select-Object -First 1)

$scProblems = @(
    if (-not $folder)                                              { 'no snapshot folder was created' }
    else {
        $f = $folder[0].FullName
        if (-not (Test-Path (Join-Path $f 'redscript_rCURRENT.log'))) { 'the redscript log was not preserved' }
        if (-not (Test-Path (Join-Path $f 'scripting.log')))          { 'the CET scripting log was not preserved' }
        if (-not (Test-Path (Join-Path $f 'deployed.txt')))           { 'no deployed list was written' }
        if (-not (Test-Path (Join-Path $f 'note.txt')))               { "the user's own words were not recorded" }
        else {
            # The user's description is the most valuable line in the folder;
            # storing it paraphrased or truncated defeats the point.
            if ((Get-Content (Join-Path $f 'note.txt') -Raw) -notmatch 'near a door') { 'the note was not stored verbatim' }
        }
        $dep = if (Test-Path (Join-Path $f 'deployed.txt')) { Get-Content (Join-Path $f 'deployed.txt') -Raw } else { '' }
        if ($dep -notmatch 'Deployed\.archive')   { 'deployed.txt missed an installed archive' }
        if ($dep -notmatch 'SomeScriptMod')       { 'deployed.txt missed a non-archive mod' }
    }
)
if ($scProblems) { Bad 'crash snapshot: it preserves the volatile logs and what is deployed' ($scProblems -join "`n") }
else             { Ok  'crash snapshot: it preserves the volatile logs and what is deployed' }

# The whole point of the ordering is that the next move is a question. If the
# tool stops printing it, the step that saves the hour is the one that vanishes.
if ($snapText -match '(?i)what quest was active' -and $snapText -match '(?i)what were you doing') {
    Ok 'crash snapshot: it ends by telling you to ask the user, not to theorise'
} else {
    Bad 'crash snapshot: it ends by telling you to ask the user, not to theorise' "the prompt to ask the user is missing:`n$snapText"
}

# ======================================================== naming a real mod ==
#
# A suspect list that names an uninstalled mod discredits every other name in it.
# The guard has to FAIL on the absent one - a checker that only ever agrees is
# the same as no checker.

$presentTool = Join-Path $Root 'skills\cyberwise\tools\Test-ModPresent.ps1'
$pmGame = Join-Path $sandbox 'modpresent'
foreach ($d in 'archive\pc\mod', 'r6\scripts', 'bin\x64\plugins\cyber_engine_tweaks\mods') {
    New-Item -ItemType Directory -Path (Join-Path $pmGame $d) -Force | Out-Null
}
Set-Content -LiteralPath (Join-Path $pmGame 'archive\pc\mod\RealMod.archive') 'x' -NoNewline
New-Item -ItemType Directory -Path (Join-Path $pmGame 'r6\scripts\ScriptedMod') -Force | Out-Null

$pmOut = Get-AllOutput { & $presentTool -GameRoot $pmGame -Name 'RealMod','ScriptedMod' }
$pmCode = $LASTEXITCODE
$missOut = Get-AllOutput { & $presentTool -GameRoot $pmGame -Name 'RealMod','GhostMod' }
$missCode = $LASTEXITCODE

$pmProblems = @(
    if ($pmCode -ne 0)                        { 'installed mods were reported as missing' }
    if ($pmOut -notmatch ([regex]::Escape('archive\pc\mod')))  { 'it did not say WHERE the mod lives' }
    if ($missCode -eq 0)                      { 'an uninstalled mod passed the check' }
    if ($missOut -notmatch 'GhostMod')        { 'the absent mod was not named' }
    if ($missOut -notmatch '(?i)not installed|NOT FOUND') { 'the output does not say it is not installed' }
)
if ($pmProblems) { Bad 'mod present: an uninstalled mod fails the check and is named' ($pmProblems -join "`n") }
else             { Ok  'mod present: an uninstalled mod fails the check and is named' }

# A mod can be found under any of the layouts, not just archives - a checker
# that only knows about archive\pc\mod calls every script mod uninstalled.
$kindOut = Get-AllOutput { & $presentTool -GameRoot $pmGame -Name 'ScriptedMod' }
if ($kindOut -match 'redscript:') { Ok 'mod present: a non-archive mod is found in its own layout' }
else { Bad 'mod present: a non-archive mod is found in its own layout' "a redscript mod was not located:`n$kindOut" }

# ==================================================== physical input inventory ==
#
# The tool reported 58 bindings on the install this was written against and every
# one belonged to a mod. It knew nothing about the hardware, so it could not say
# the sentence that would have ended a five-hour hunt in a minute: "you have more
# than one keyboard attached."
#
# These assert the inventory says something rather than just listing devices - a
# list nobody interprets is exactly what sat in a report all evening changing
# nothing.

$devOut = Get-AllOutput { & $hkTool -Devices }
$devProblems = @(
    if ($devOut -notmatch '(?i)keyboards present')                    { 'no keyboard count reported' }
    if ($devOut -notmatch '(?i)physical' -or $devOut -notmatch '(?i)virtual') { 'physical and virtual are not distinguished' }
    # It must reach a CONCLUSION either way, not leave the reader to count rows.
    if ($devOut -notmatch '(?i)MORE THAN ONE PHYSICAL KEYBOARD|One physical keyboard') { 'no verdict on how many keyboards there are' }
)
if ($devProblems) { Bad 'devices: the inventory states a finding, not just a list' ($devProblems -join "`n") }
else              { Ok  'devices: the inventory states a finding, not just a list' }

# The advice only earns its place if it carries the fact that makes it
# actionable: a keyboard that is switched OFF still enumerates. Without that
# sentence the reader unplugs nothing, because the spare board "isn't on".
if ($devOut -match '(?i)MORE THAN ONE PHYSICAL KEYBOARD') {
    if ($devOut -match '(?i)switched OFF' -and $devOut -match '(?i)enumerat') {
        Ok 'devices: the multi-keyboard warning says a powered-off board still counts'
    } else {
        Bad 'devices: the multi-keyboard warning says a powered-off board still counts' 'the warning omits the fact that makes it actionable'
    }
} else {
    Skip 'devices: the multi-keyboard warning says a powered-off board still counts' 'this machine has one physical keyboard'
}

# ================================================ backups stay in the sandbox ==
#
# The tool wrote every backup to a fixed path under %USERPROFILE%, so running the
# TEST SUITE wrote into the live user's modlist vault. It was found holding 415
# junk files - 411 of them this suite's own "aio.archive" fixture, twelve bytes
# each, burying the backups of a hand-built 744-line load order.
#
# A test that damages the thing it is testing is not a test. This asserts the
# damage cannot recur: a run against a sandbox backs up inside the sandbox.

$bkGame = Join-Path $sandbox 'backuploc'
$bkMod  = Join-Path $bkGame 'archive\pc\mod'
New-Item -ItemType Directory -Path $bkMod -Force | Out-Null
New-FixtureArchive -Path (Join-Path $bkMod 'one.archive') -Hashes @([uint64]1)
New-FixtureArchive -Path (Join-Path $bkMod 'two.archive') -Hashes @([uint64]2)
# Wrong order AND a rule that says so: -Fix only writes when it has something to
# fix, and a run that writes nothing takes no backup - which would make this test
# pass for the wrong reason.
Set-Content -LiteralPath (Join-Path $bkMod 'modlist.txt') "two.archive`none.archive`n" -NoNewline
$bkRules = Join-Path $bkGame 'rules.psd1'
Set-Content -LiteralPath $bkRules @'
@{ Rules = @(
    @{ Before = 'one.archive'; After = 'two.archive'; Why = 'forces a rewrite so a backup is taken' }
) }
'@

$realVault = Join-Path $env:USERPROFILE 'Saved Games\CD Projekt Red\Cyberpunk 2077\Cyberwise\modlist-backups'
$before = if (Test-Path -LiteralPath $realVault) { @(Get-ChildItem $realVault -File).Count } else { 0 }

$null = Get-AllOutput { & $repairTool -ModDir $bkMod -RulesFile $bkRules -Fix -SkipScan }

$after = if (Test-Path -LiteralPath $realVault) { @(Get-ChildItem $realVault -File).Count } else { 0 }
$sandboxVault = Join-Path $bkGame '_loadorder\modlist-backups'
$bkProblems = @(
    if ($after -ne $before) { "the run added $($after - $before) file(s) to the REAL vault at $realVault" }
    if (-not (Test-Path -LiteralPath $sandboxVault)) { 'no backup was written beside the sandbox' }
    elseif (-not @(Get-ChildItem $sandboxVault -File).Count) { 'the sandbox backup folder is empty' }
)
if ($bkProblems) { Bad 'backups: a sandbox run backs up in the sandbox, not the user vault' ($bkProblems -join "`n") }
else             { Ok  'backups: a sandbox run backs up in the sandbox, not the user vault' }

# ==================================================== wildcard precedence ====
#
# A precedence rule names an archive exactly, which breaks for every mod that
# renames its archive when you switch variant - a skin tone, a hair colour. The
# rule stops applying, and it does so SILENTLY: nothing errors, the new archive
# is merely unlisted, and unlisted sorts LAST. A skin texture that must beat a
# catch-all AIO ends up losing to it, and the only symptom is that the character
# looks wrong.

$wcGame = Join-Path $sandbox 'wildcards'
$wcMod  = Join-Path $wcGame 'archive\pc\mod'
New-Item -ItemType Directory -Path $wcMod -Force | Out-Null
$wcRules = Join-Path $wcGame 'rules.psd1'

function Reset-WcFixture {
    param([string] $ToneArchive)
    Get-ChildItem $wcMod -File | Remove-Item -Force
    New-FixtureArchive -Path (Join-Path $wcMod $ToneArchive) -Hashes @([uint64]1)
    New-FixtureArchive -Path (Join-Path $wcMod 'aio.archive') -Hashes @([uint64]2)
    # Only the AIO is listed: this is the state a variant swap leaves behind.
    Set-Content -LiteralPath (Join-Path $wcMod 'modlist.txt') "aio.archive`n" -NoNewline
}
function Get-WcList { @(Get-Content (Join-Path $wcMod 'modlist.txt') | Where-Object { $_ }) }

Set-Content -LiteralPath $wcRules @'
@{ Rules = @(
    @{ Before = 'skin_BODY_*.archive'
       After  = 'aio.archive'
       Why    = 'whichever tone is installed still beats the catch-all' }
) }
'@

# The rule never names FAIR or VANILLA. If it only works for the tone someone
# typed into the rules file, it has not solved anything.
$wcFails = @()
foreach ($tone in 'skin_BODY_FAIR.archive', 'skin_BODY_VANILLA.archive') {
    Reset-WcFixture -ToneArchive $tone
    $null = Get-AllOutput { & $repairTool -ModDir $wcMod -RulesFile $wcRules -Fix -SkipScan }
    $l = Get-WcList
    $iTone = [array]::IndexOf($l, $tone); $iAio = [array]::IndexOf($l, 'aio.archive')
    if ($iTone -lt 0)       { $wcFails += "$tone was never listed at all" }
    elseif ($iTone -gt $iAio) { $wcFails += "$tone landed at $iTone, after the AIO at $iAio" }
}
if ($wcFails) { Bad 'wildcards: a pattern rule positions whichever variant is installed' ($wcFails -join "`n") }
else          { Ok  'wildcards: a pattern rule positions whichever variant is installed' }

# A pattern matching nothing is the normal case for a mod you have not installed.
# It must report and move on - not throw, and not invent an entry for a name that
# is a pattern rather than a file.
Reset-WcFixture -ToneArchive 'skin_BODY_FAIR.archive'
Set-Content -LiteralPath $wcRules @'
@{ Rules = @(
    @{ Before = 'nothing_matches_*.archive'; After = 'aio.archive'; Why = 'absent mod' }
) }
'@
$wcMiss = Get-AllOutput { & $repairTool -ModDir $wcMod -RulesFile $wcRules -Fix -SkipScan }
$missProblems = @(
    if ($wcMiss -notmatch 'pattern matched nothing') { 'an unmatched pattern was not reported as skipped' }
    if ((Get-WcList) -contains 'nothing_matches_*.archive') { 'the pattern itself was inserted into modlist.txt as if it were an archive' }
)
if ($missProblems) { Bad 'wildcards: a pattern matching nothing is skipped, not inserted' ($missProblems -join "`n") }
else               { Ok  'wildcards: a pattern matching nothing is skipped, not inserted' }

# `*` on both sides pairs every archive with every other one. That is a typo, and
# obeying it would reorder the entire load order into an arbitrary shape - the
# single most destructive thing this tool could do while reporting success.
Get-ChildItem $wcMod -File | Remove-Item -Force
$wcMany = 1..20 | ForEach-Object { "many_$_.archive" }
foreach ($n in $wcMany) { New-FixtureArchive -Path (Join-Path $wcMod $n) -Hashes @([uint64]1) }
Set-Content -LiteralPath (Join-Path $wcMod 'modlist.txt') (($wcMany -join "`n") + "`n") -NoNewline
$wcBefore = Get-WcList
Set-Content -LiteralPath $wcRules @'
@{ Rules = @(
    @{ Before = '*.archive'; After = '*.archive'; Why = 'a typo, not an intention' }
) }
'@
$wcBroad = Get-AllOutput { & $repairTool -ModDir $wcMod -RulesFile $wcRules -Fix -SkipScan }
$broadProblems = @(
    if ($wcBroad -notmatch 'pattern too broad') { 'an all-pairs pattern was not refused' }
    if (((Get-WcList) -join '|') -ne ($wcBefore -join '|')) { 'the load order was reordered by an all-pairs pattern' }
)
if ($broadProblems) { Bad 'wildcards: an over-broad pattern is refused, not obeyed' ($broadProblems -join "`n") }
else                { Ok  'wildcards: an over-broad pattern is refused, not obeyed' }

# ========================================================= resource paths ====
#
# The table turns archive hashes into file names, which is the difference between
# "3 of 16 files lost" and naming the skin material template. Two ways it can be
# wrong, and both are silent: it can resolve the WRONG path (a reader bug in the
# binary search or the front-coded decode), or it can quietly resolve nothing at
# all and leave every report back where it started.

$resolver = Join-Path $Root 'skills\cyberwise-conflicts\tools\Resolve-ResourcePath.ps1'
$cwpx     = Join-Path $Root 'skills\cyberwise-conflicts\data\resource-paths-2.51.cwpx'

if (-not (Test-Path -LiteralPath $cwpx)) {
    Skip 'resource paths: hashes resolve to names' 'the vendored table is not in this checkout'
} else {
    . $resolver

    # FNV-1a is defined on WRAPPING 64-bit arithmetic, and PowerShell does not
    # wrap - `[uint64] * [uint64]` promotes to double and then fails the cast.
    # The first version produced 0xCBF29CE484222337 for every input, which is the
    # offset basis XORed once: a constant, and a plausible-looking one.
    $knownPath = 'base\worlds\03_night_city\_compiled\default\exterior_-14_-18_1_1.streamingsector'
    $h = Get-ResourceHash $knownPath
    # [Convert]::ToUInt64(..,16), NOT a 0x literal. PowerShell parses a hex
    # literal with the high bit set as a NEGATIVE Int64, so `[uint64]0x8000...`
    # throws at runtime - and this assertion silently vanished from the suite
    # rather than failing, because a thrown statement prints to stderr and skips
    # both branches. Half of all 64-bit hashes have that bit set.
    $expect = [Convert]::ToUInt64('800008F5BA040F7E', 16)
    if ($h -eq $expect) { Ok 'resource paths: FNV-1a wraps at 64 bits' }
    else { Bad 'resource paths: FNV-1a wraps at 64 bits' ("hashed to 0x{0:X16}, expected 0x800008F5BA040F7E" -f $h) }

    if ((Resolve-ResourceHash -Hash $h) -eq $knownPath) { Ok 'resource paths: a known hash resolves to its path' }
    else { Bad 'resource paths: a known hash resolves to its path' "got '$(Resolve-ResourceHash -Hash $h)'" }

    # Block boundaries. Paths are front-coded in blocks, so each entry is
    # rebuilt from the one before it - an off-by-one in the walk returns a
    # NEIGHBOURING path, which is the worst kind of wrong because it looks
    # entirely reasonable in a conflict report.
    $edges = @{
        'base\characters\common\skin\face\microdetail_n.xbm' = $null
        'base\materials\skin.mt'                             = $null
        'engine\materials\defaults\default.sp'               = $null
    }
    $wrong = @()
    foreach ($p in @($edges.Keys)) {
        $got = Resolve-ResourceHash -Hash (Get-ResourceHash $p)
        if ($got -ne $p) { $wrong += "$p -> '$got'" }
    }
    if ($wrong) { Bad 'resource paths: several real paths round-trip exactly' ($wrong -join "`n") }
    else        { Ok  'resource paths: several real paths round-trip exactly' }

    # The reverse direction, which is what makes quest work possible: you know
    # the shape of what you want and need the hashes to hunt for inside mod
    # archives. A pattern that silently matches nothing reads exactly like a
    # quest no mod touches - the same wrong answer, from the opposite direction.
    $found = Find-ResourcePath -Like '*\sq026\*.questphase'
    $findProblems = @(
        if (-not $found -or $found.Count -lt 5) { "pattern search returned $($found.Count) matches for a quest known to have dozens" }
        if ($found | Where-Object { $_.Path -notlike '*sq026*' }) { 'a match does not contain the pattern' }
    )
    # Every hash it hands back must resolve to the path it came with, or the
    # archive scan downstream hunts for hashes of nothing.
    $sample = @($found | Select-Object -First 5)
    foreach ($f in $sample) {
        if ((Resolve-ResourceHash -Hash $f.Hash) -ne $f.Path) { $findProblems += "hash for $($f.Path) does not resolve back" }
    }
    if ($findProblems) { Bad 'resource paths: a wildcard search finds paths and usable hashes' ($findProblems -join "`n") }
    else               { Ok  'resource paths: a wildcard search finds paths and usable hashes' }

    # A miss must be $null, never a nearby path. The table covers the BASE GAME,
    # so a mod's own resource legitimately misses - and a reader that returned
    # its binary-search neighbour would name an innocent file in every report.
    $miss = Resolve-ResourceHash -Hash ([uint64]0x0123456789ABCDEF)
    if ($null -eq $miss) { Ok 'resource paths: an unknown hash returns nothing, not a neighbour' }
    else { Bad 'resource paths: an unknown hash returns nothing, not a neighbour' "invented '$miss'" }

    # KNOWN IS NOT SHIPPED. Upstream's schema 2.0 lists ~207,000 real game
    # paths the game does not ship (cut content, source assets). The 2.31 table
    # mixed them in, and 19 of 20 sampled resolved as "base game". A name must
    # still come back - naming is what the table is for - but only a shipped
    # path may answer "the base game has this". Both paths below are straight
    # out of upstream's tables: the player entity ships in every version, the
    # interceptor flasher is in `unshipped` and in no version's `files_` table.
    $shipPath = 'base\characters\entities\player\player_wa_fpp.ent'
    $cutPath  = 'base\vehicles\cars\v_007_interceptor\v_007_interceptor_flasher.mesh'
    $cutFound = @(Find-ResourcePath -Like '*\v_007_interceptor_flasher.mesh')
    $shipBad = @(
        if ((Test-ResourceShipped (Get-ResourceHash $shipPath)) -ne $true) { "a file every version ships did not read as shipped" }
        if ((Resolve-ResourceHash (Get-ResourceHash $cutPath)) -ne $cutPath) { "an unshipped path was not NAMED - the name is still wanted" }
        if ((Test-ResourceShipped (Get-ResourceHash $cutPath)) -ne $false) { "an unshipped path read as shipped - this is the 2.31 bug" }
        if ($null -ne (Test-ResourceShipped ([uint64]0x0123456789ABCDEF))) { "an unknown hash was given a shipped verdict instead of `$null" }
        if ($cutFound.Count -ne 1 -or $cutFound[0].Shipped -ne $false) { "a wildcard search did not carry the shipped flag" }
    )
    if ($shipBad) { Bad 'resource paths: a known path is not the same as a shipped file' ($shipBad -join "`n") }
    else          { Ok  'resource paths: a known path is not the same as a shipped file' }
}

# ================================================================= bisect ====
#
# A bisect round is twenty repetitions of "move this set, record it, put it
# back". The failure that costs the most is not a crash - it is a round that
# parked less than it claimed, because a configuration nobody recorded still
# produces a result, and a clean one is indistinguishable from a real one.
#
# -Launch is deliberately not exercised. Starting a game is not something a test
# suite should do to somebody's machine.

$bisectTool = Join-Path $Root 'skills\cyberwise-crashes\tools\Invoke-BisectRound.ps1'

# The tool refuses to move mod files while Cyberpunk is running, and it is right
# to. But that refusal is about the REAL install, not this sandbox, and it THROWS
# rather than returning - so an open game window kills the rest of the suite.
#
# Under the mutation harness that surfaced as "the restore did not put the tree
# back" on every mutation from here on: a message accusing the harness of leaving
# a mutated file behind, when the only thing wrong was that someone was playing.
# An environmental stop must say it is environmental.
$bisectBlocked = @(Get-Process -Name 'Cyberpunk2077' -ErrorAction SilentlyContinue).Count -gt 0
if ($bisectBlocked) {
    foreach ($n in 'a round parks exactly the named set, and records it',
                   'an unresolvable name refuses the whole round',
                   'restore puts the round back from its manifest',
                   '-Plan reports without touching anything',
                   'a round the manager undid is reported as void',
                   'a name cannot escape the game directory',
                   'a doctored manifest cannot write outside the game directory',
                   'a parked file that vanished is reported, not skipped') {
        Skip "bisect: $n" 'Cyberpunk 2077 is running - the tool refuses to move mod files, correctly'
    }
} else {
$bgame = Join-Path $sandbox 'bisectgame'
$brecs = Join-Path $sandbox 'bisectrecords'
New-Item -ItemType Directory -Path (Join-Path $bgame 'bin\x64') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $bgame 'bin\x64\Cyberpunk2077.exe') 'stub' -NoNewline
New-Item -ItemType Directory -Path (Join-Path $bgame 'archive\pc\mod') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $bgame 'r6\scripts\ScriptMod') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $bgame 'archive\pc\mod\alpha.archive') 'a' -NoNewline
Set-Content -LiteralPath (Join-Path $bgame 'archive\pc\mod\beta.archive')  'b' -NoNewline
Set-Content -LiteralPath (Join-Path $bgame 'r6\scripts\ScriptMod\x.reds')  'x' -NoNewline

# Names as a human types them: a bare archive name and a script folder. Demanding
# full relative paths turns every round into transcription work.
$cutFile = Join-Path $sandbox 'cut1.txt'
Set-Content -LiteralPath $cutFile "alpha`nScriptMod`n"

$bOut = Get-AllOutput { & $bisectTool -GameRoot $bgame -Round 'A' -Park $cutFile -RecordDir $brecs }
$parkedA = Join-Path $bgame '_bisect_parked\A'
$problems = @(
    if (Test-Path -LiteralPath (Join-Path $bgame 'archive\pc\mod\alpha.archive')) { 'alpha.archive was not parked' }
    if (Test-Path -LiteralPath (Join-Path $bgame 'r6\scripts\ScriptMod'))          { 'the script folder was not parked' }
    if (-not (Test-Path -LiteralPath (Join-Path $bgame 'archive\pc\mod\beta.archive'))) { 'it parked something that was not on the list' }
    if (-not (Test-Path -LiteralPath (Join-Path $parkedA 'archive\pc\mod\alpha.archive'))) { 'the parked archive is not under the round folder' }
    if (-not (Test-Path -LiteralPath (Join-Path $brecs 'A.json')))                 { 'no manifest was written for the round' }
)
if ($problems) { Bad 'bisect: a round parks exactly the named set, and records it' ($problems -join "`n") }
else           { Ok  'bisect: a round parks exactly the named set, and records it' }

# The one that matters most. A name that resolves to nothing must stop the round
# rather than quietly park a subset.
$bBad = Get-AllOutput { & $bisectTool -GameRoot $bgame -Round 'B' -Park @('beta', 'does-not-exist') -RecordDir $brecs }
$partial = @(
    if (-not (Test-Path -LiteralPath (Join-Path $bgame 'archive\pc\mod\beta.archive'))) { 'it parked the resolvable half of a bad list' }
    if (Test-Path -LiteralPath (Join-Path $brecs 'B.json'))                             { 'it recorded a round it refused to arm' }
    if ($bBad -notmatch 'do not resolve')                                               { 'it did not say which names were unresolvable' }
)
if ($partial) { Bad 'bisect: an unresolvable name refuses the whole round' ($partial -join "`n") }
else          { Ok  'bisect: an unresolvable name refuses the whole round' }

& $bisectTool -GameRoot $bgame -Round 'A' -Restore -RecordDir $brecs *>$null
$restored = @(
    if (-not (Test-Path -LiteralPath (Join-Path $bgame 'archive\pc\mod\alpha.archive'))) { 'the archive did not come back' }
    if (-not (Test-Path -LiteralPath (Join-Path $bgame 'r6\scripts\ScriptMod\x.reds')))  { 'the script folder did not come back' }
)
if ($restored) { Bad 'bisect: restore puts the round back from its manifest' ($restored -join "`n") }
else           { Ok  'bisect: restore puts the round back from its manifest' }

# -Plan has to answer the same question as arming, without touching anything. A
# dry run that moves files is not a dry run, and one that hides a bad name is
# worse than none - the point is to find the bad name before the round.
$planOut = Get-AllOutput { & $bisectTool -GameRoot $bgame -Round 'P' -Park @('beta', 'not-a-mod') -Plan -RecordDir $brecs }
$planProblems = @(
    if ($planOut -notmatch 'would park')                                                { 'it did not say what would move' }
    if ($planOut -notmatch 'NO MATCH')                                                  { 'it did not name the unresolvable entry' }
    if (-not (Test-Path -LiteralPath (Join-Path $bgame 'archive\pc\mod\beta.archive'))) { 'the plan moved a file' }
    if (Test-Path -LiteralPath (Join-Path $brecs 'P.json'))                             { 'the plan wrote a manifest' }
)
if ($planProblems) { Bad 'bisect: -Plan reports without touching anything' ($planProblems -join "`n") }
else               { Ok  'bisect: -Plan reports without touching anything' }

# A round is armed while the manager still believes the mods are deployed, so any
# deployment silently puts them all back. That round then scores as a result on a
# configuration nobody recorded - the exact false answer this whole file is
# organised around.
Set-Content -LiteralPath (Join-Path $sandbox 'cut-undo.txt') "beta`n"
& $bisectTool -GameRoot $bgame -Round 'D' -Park (Join-Path $sandbox 'cut-undo.txt') -RecordDir $brecs *>$null
Set-Content -LiteralPath (Join-Path $bgame 'archive\pc\mod\beta.archive') 'redeployed' -NoNewline
$statusOut = Get-AllOutput { & $bisectTool -GameRoot $bgame -Status -RecordDir $brecs }
if ($statusOut -match 'back in the game directory') { Ok 'bisect: a round the manager undid is reported as void' }
else { Bad 'bisect: a round the manager undid is reported as void' "status did not notice a parked file had reappeared:`n$statusOut" }
& $bisectTool -GameRoot $bgame -Round 'D' -Restore -RecordDir $brecs *>$null

# SECURITY: a name in a cut list must not be able to leave the game directory.
# `..\..\Documents\x` resolves perfectly well - just not where anyone intended -
# and before containment existed this MOVED a file with nothing to do with the
# game into the park folder, reported success, and wrote it into a manifest.
# A cut list is exactly the kind of thing that arrives pasted from a forum or
# generated by an agent reading untrusted text.
$escapeVault = Join-Path $sandbox 'outside-the-game'
New-Item -ItemType Directory -Path $escapeVault -Force | Out-Null
$precious = Join-Path $escapeVault 'precious.txt'
Set-Content -LiteralPath $precious 'do not move me' -NoNewline
Set-Content -LiteralPath (Join-Path $sandbox 'cut-escape.txt') "..\outside-the-game\precious.txt"

$escOut = Get-AllOutput { & $bisectTool -GameRoot $bgame -Round 'ESC' -Park (Join-Path $sandbox 'cut-escape.txt') -RecordDir $brecs }
$escProblems = @(
    if (-not (Test-Path -LiteralPath $precious))        { 'a file outside the game directory was moved' }
    if ($escOut -notmatch 'outside the game directory') { 'it did not say why the name was refused' }
    if (Test-Path -LiteralPath (Join-Path $brecs 'ESC.json')) { 'it recorded a round built from an escaping name' }
)
if ($escProblems) { Bad 'bisect: a name cannot escape the game directory' ($escProblems -join "`n") }
else              { Ok  'bisect: a name cannot escape the game directory' }

# The manifest is a file like any other, so restore has to check too - otherwise
# a doctored one writes wherever it likes.
$forged = Join-Path $brecs 'FORGED.json'
[pscustomobject]@{
    Round = 'FORGED'; ParkedAt = '2026-01-01 00:00'; GameRoot = $bgame
    ParkDir = (Join-Path $bgame '_bisect_parked\FORGED')
    Items = @([pscustomobject]@{ Rel = '..\outside-the-game\planted.txt' })
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $forged -Encoding UTF8
$parkedForge = Join-Path $bgame '_bisect_parked\FORGED\..\outside-the-game\planted.txt'
New-Item -ItemType Directory -Path (Split-Path -Parent $parkedForge) -Force | Out-Null
Set-Content -LiteralPath $parkedForge 'planted' -NoNewline

$forgeOut = Get-AllOutput { & $bisectTool -GameRoot $bgame -Round 'FORGED' -Restore -RecordDir $brecs }
if (Test-Path -LiteralPath (Join-Path $escapeVault 'planted.txt')) {
    Bad 'bisect: a doctored manifest cannot write outside the game directory' 'restore wrote a file outside the game root'
} else {
    Ok  'bisect: a doctored manifest cannot write outside the game directory'
}

# A file missing from the park folder means something else moved it - a redeploy,
# a cleanup, another round - and every round since is suspect. Saying so is the
# whole value; restoring what is left and reporting success is the failure.
#
# Its own archive, not one an earlier round touched: sharing a fixture across
# rounds makes a mutation in one place cascade into unrelated failures here, and
# a noisy blast radius is how a mutation stops naming the thing it broke.
Set-Content -LiteralPath (Join-Path $bgame 'archive\pc\mod\gamma.archive') 'g' -NoNewline
Set-Content -LiteralPath (Join-Path $sandbox 'cut2.txt') "gamma`n"
& $bisectTool -GameRoot $bgame -Round 'C' -Park (Join-Path $sandbox 'cut2.txt') -RecordDir $brecs *>$null
Remove-Item -LiteralPath (Join-Path $bgame '_bisect_parked\C\archive\pc\mod\gamma.archive') -Force
$bLost = Get-AllOutput { & $bisectTool -GameRoot $bgame -Round 'C' -Restore -RecordDir $brecs }
if ($bLost -match 'NOT in the park folder') { Ok 'bisect: a parked file that vanished is reported, not skipped' }
else { Bad 'bisect: a parked file that vanished is reported, not skipped' "restore said nothing about the missing file:`n$bLost" }
}

# ================================================================ dossier ====
#
# One mod, every layer. The failure mode this guards is a report that says a mod
# ships things it does not: a dossier is read as an inventory, and an invented
# layer sends somebody looking for a file that was never there.

$dossierTool = Join-Path $Root 'skills\cyberwise-reports\tools\New-ModDossier.ps1'
$dgame  = Join-Path $sandbox 'dossiergame'
$dstage = Join-Path $sandbox 'dossierstaging'
New-Item -ItemType Directory -Path (Join-Path $dgame 'bin\x64') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $dgame 'bin\x64\Cyberpunk2077.exe') 'stub' -NoNewline
New-Item -ItemType Directory -Path (Join-Path $dgame 'archive\pc\mod') -Force | Out-Null

# One staged mod: an archive and a CET folder with no init.lua. Note what it does
# NOT ship - no tweaks, no scripts, no input xml - because that is the assertion.
$dmod = Join-Path $dstage 'Spaced Name-4242-1-0-1700000000'
foreach ($rel in 'archive\pc\mod\fixture.archive', 'bin\x64\plugins\cyber_engine_tweaks\mods\fixture\readme.txt') {
    $p = Join-Path $dmod $rel
    New-Item -ItemType Directory -Path (Split-Path $p) -Force | Out-Null
    Set-Content -LiteralPath $p 'x' -NoNewline
}
# Deployed, but never added to modlist.txt - the silent bottom-of-the-stack case.
Set-Content -LiteralPath (Join-Path $dgame 'archive\pc\mod\fixture.archive') 'x' -NoNewline
Set-Content -LiteralPath (Join-Path $dgame 'archive\pc\mod\modlist.txt') "someone_else.archive`n" -NoNewline

$dHtml = Join-Path $sandbox 'dossier.html'
# Typed without the space, the way a mod page writes it.
$dOut = Get-AllOutput { & $dossierTool -Mod 'SpacedName' -GameRoot $dgame -StagingRoot $dstage -Html $dHtml }

$problems = @(
    if ($dOut -notmatch 'Spaced Name')  { 'punctuation-insensitive matching failed - "SpacedName" did not find "Spaced Name"' }
    if ($dOut -notmatch 'not in modlist\.txt') { 'an archive missing from modlist.txt was not reported as losing every contest' }
    if ($dOut -notmatch 'no init\.lua')  { 'a CET folder with no init.lua was not reported as doing nothing' }
    # The bug this exists for: $layers[$missing] is $null, and @($null) has ONE
    # element, so every absent layer reported "1 of 1 file(s) deployed" - because
    # Join-Path with a null tail resolves to the game root, which exists.
    foreach ($absent in 'tweakxl', 'redscript', 'input', 'asi', 'red4ext', 'redmod') {
        if ($dOut -match "(?m)^\s+$absent\s") { "reported a '$absent' layer for a mod that ships none" }
    }
)
if ($problems) { Bad 'dossier: it reports the layers a mod ships, and no others' ($problems -join "`n") }
else           { Ok  'dossier: it reports the layers a mod ships, and no others' }

# Every HTML report here has a markdown twin. For the dossier the markdown is
# the MORE exposed of the two - it is what gets pasted into a help thread - so
# the redaction has to hold on that side as well.
$dMd = Join-Path $sandbox 'dossier.md'
$null = Get-AllOutput { & $dossierTool -Mod 'SpacedName' -GameRoot $dgame -StagingRoot $dstage -Html $dHtml -Md $dMd }
$dMdText = Get-Content -LiteralPath $dMd -Raw
$dMdBad = @(
    if ($dMdText -notmatch '(?m)^# Spaced Name') { 'the markdown does not name the mod' }
    if ($dMdText -notmatch '(?m)^\| Layer \| State \| Detail \|') { 'the markdown has no layer table' }
    if ($dMdText -notmatch 'not in modlist\.txt') { 'the markdown drops the finding the HTML reports' }
    if ($dMdText -match "(?i)\\$([regex]::Escape($env:USERNAME))\b") { 'the Windows username is in the markdown' }
)
if ($dMdBad) { Bad 'dossier: the markdown variant carries the same facts, redacted' ($dMdBad -join "`n") }
else         { Ok  'dossier: the markdown variant carries the same facts, redacted' }

$dHtmlText = Get-Content -LiteralPath $dHtml -Raw
$dLeaks = @(
    if ($dHtmlText -match "(?i)\\$([regex]::Escape($env:USERNAME))\b") { 'the Windows username is in the dossier HTML' }
    if ($dHtmlText -notmatch 'Spaced Name')                            { 'the HTML does not name the mod' }
)
if ($dLeaks) { Bad 'dossier: the page is safe to hand to someone else' ($dLeaks -join "`n") }
else         { Ok  'dossier: the page is safe to hand to someone else' }

# ========================================================== script cache =====
#
# "The .reds file is in r6\scripts" and "that code is running" are different
# claims. The bundle is built at launch, so a mod deployed since then is
# installed, enabled, correct and doing nothing - with no sign in game.
#
# Every assertion here is a false-alarm class that this tool actually produced
# against a real install before it was fixed. Eleven mods were flagged; one was
# real. A checker that cries wolf gets switched off, so the fixtures below are
# built from the ten that were wrong.

$scTool = Join-Path $Root 'skills\cyberwise\tools\Test-ScriptsLive.ps1'
$scGame = Join-Path $sandbox 'scriptcache'
New-Item -ItemType Directory -Path (Join-Path $scGame 'bin\x64') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $scGame 'bin\x64\Cyberpunk2077.exe') 'stub' -NoNewline
New-Item -ItemType Directory -Path (Join-Path $scGame 'r6\logs') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $scGame 'r6\cache\modded') -Force | Out-Null

$scBundle = Join-Path $scGame 'r6\cache\modded\final.redscripts.modded'
$scBuilt  = (Get-Date).AddDays(-2)

# A bundle is a blob with a null-terminated ASCII symbol pool. Module-qualified
# and bare names both occur; both must resolve.
$scPool = @(
    'PlayerPuppet', 'gameObject', 'ScriptedPuppet'
    'ModAWidget', 'Fixture.ModA.ModAHelper'
    'Fixture.ModC.ModCReal'
    'Fixture.ModD.ModDCore'
) -join "`0"
[IO.File]::WriteAllBytes($scBundle, [Text.Encoding]::ASCII.GetBytes("REDS`0$scPool`0"))

# The .ts beside it: u64 nanoseconds since the Unix epoch, then 8 reserved bytes.
$ns = [uint64]([DateTimeOffset]$scBuilt).ToUnixTimeMilliseconds() * 1000000
$tsBytes = New-Object byte[] 16
[Array]::Copy([BitConverter]::GetBytes($ns), $tsBytes, 8)
[IO.File]::WriteAllBytes([IO.Path]::ChangeExtension($scBundle, '.ts'), $tsBytes)

function New-ScriptLog {
    param([string]$Name, [datetime]$When, [string]$Output, [switch]$Failed)
    $body = "[INFO - $($When.ToString('ddd, dd MMM yyyy HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)) -0400] Compiling files in x`n"
    if (-not $Failed) { $body += "[INFO - x] Compilation complete`n" }
    $body += "[INFO - x] Output successfully saved to $Output`n"
    Set-Content -LiteralPath (Join-Path $scGame "r6\logs\$Name") -Value $body -NoNewline
}

# The launch that produced the live bundle...
New-ScriptLog -Name 'redscript_r2099-01-01_00-00-00.log' -When $scBuilt -Output $scBundle
# ...and a LATER compile test, which is what rCURRENT holds. Note the archived
# log above is named for a date it does not contain: that is redscript's rotation
# scheme, and reading the filename sends you to the wrong run.
New-ScriptLog -Name 'redscript_rCURRENT.log' -When (Get-Date) -Output (Join-Path $env:TEMP 'scc_test_deadbeef\final.redscripts')

function New-ScriptMod {
    param([string]$Name, [string]$Body, [datetime]$Stamp)
    $d = Join-Path $scGame "r6\scripts\$Name"
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    $f = Join-Path $d "$Name.reds"
    Set-Content -LiteralPath $f -Value $Body -NoNewline
    (Get-Item -LiteralPath $f).LastWriteTime = $Stamp
}

# In the bundle: must not be flagged.
New-ScriptMod -Name 'ModA' -Stamp $scBuilt.AddDays(-1) -Body @'
module Fixture.ModA
public class ModAWidget {
  public func Run() -> Void {}
}
public func ModAHelper() -> Void {}
'@

# Deployed AFTER the build: the one real signal.
New-ScriptMod -Name 'ModB' -Stamp (Get-Date) -Body @'
module Fixture.ModB
public class ModBBrandNew {
  public func Run() -> Void {}
}
'@

# Documents its own API in a block comment. Parsing that as a declaration
# reported a working mod as broken.
# The documented signatures sit at COLUMN ZERO inside the comment, which is how
# mods actually write these blocks - and it is what makes comment-stripping
# load-bearing. Indenting them here would let the top-level-only parser skip them
# for the wrong reason, and the mutation that removes comment-stripping would
# then change nothing and look undetectable. The harness caught exactly that.
New-ScriptMod -Name 'ModC' -Stamp $scBuilt.AddDays(-1) -Body @'
module Fixture.ModC
/**
public func ModCDocumentedButNotReal() -> Void
public class ModCAlsoJustDocs {}
*/
public class ModCReal {}
'@

# Conditionally compiled for a mod that is not installed: correctly absent.
New-ScriptMod -Name 'ModD' -Stamp $scBuilt.AddDays(-1) -Body @'
module Fixture.ModD
public class ModDCore {}

@if(ModuleExists("SomethingNotInstalled"))
public class ModDBridge {}
'@

$scOut = Get-AllOutput { & $scTool -GameRoot $scGame }

$problems = @(
    # The "file" line is the verdict; the test path is expected to appear further
    # down, in the note explaining why the newest run was ignored.
    if ($scOut -notmatch ('(?m)^\s+file\s+' + [regex]::Escape($scBundle))) { 'the bundle it chose is not the one the launch log names' }
    if ($scOut -match '(?m)^\s+file\s+.*scc_test_deadbeef')                { 'it chose the compile test output as the live bundle' }
    if ($scOut -notmatch 'compile test')                                   { 'it never says the newest run was a test rather than a launch' }
    if ($scOut -notmatch $scBuilt.ToString('yyyy-MM-dd HH:mm'))            { 'the build time from the .ts stamp is not reported' }
)
if ($problems) { Bad 'scripts: the live bundle comes from the log, not the newest run' ($problems -join "`n") }
else           { Ok  'scripts: the live bundle comes from the log, not the newest run' }

$flagProblems = @(
    if ($scOut -notmatch 'ModB')     { 'a mod deployed after the build was not flagged - the one case that matters' }
    if ($scOut -match '(?m)^\s+ModA') { 'a mod whose symbols are in the bundle was flagged' }
    if ($scOut -match '(?m)^\s+ModC') { 'a declaration inside a block comment was treated as a real symbol' }
    if ($scOut -match '(?m)^\s+ModD') { 'an @if-gated class for an absent mod was reported as missing' }
)
if ($flagProblems) { Bad 'scripts: only a genuinely uncompiled mod is flagged' ($flagProblems -join "`n") }
else               { Ok  'scripts: only a genuinely uncompiled mod is flagged' }

# Per-mod mode has to resolve a module-qualified symbol, or every modularised mod
# reads as missing.
$scOne = Get-AllOutput { & $scTool -GameRoot $scGame -Mod 'ModA' }
if ($scOne -match 'ModAHelper\s+in the bundle') { Ok 'scripts: a module-qualified symbol resolves for a single mod' }
else { Bad 'scripts: a module-qualified symbol resolves for a single mod' "ModAHelper was not found as Fixture.ModA.ModAHelper:`n$scOne" }

# ============================================================== install ======
#
# The destructive bug this guards: an installed copy running its own uninstaller
# deleted every cyberwise* skill link BY NAME, including links belonging to a
# different copy. On a machine where someone also had the repo linked for
# development, uninstalling the app silently removed their links too. It
# happened during the first test of the installer, on a real machine.

$homeA = Join-Path $sandbox 'agentHomeA'
$copyB = Join-Path $sandbox 'otherCopy'
New-Item -ItemType Directory -Path (Join-Path $copyB 'skills\cyberwise') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $copyB 'skills\cyberwise\SKILL.md') 'placeholder' -NoNewline
Copy-Item -LiteralPath (Join-Path $Root 'install.ps1') -Destination $copyB -Force

# Link from THIS repo into a throwaway agent home...
& (Join-Path $Root 'install.ps1') -ClaudeHome $homeA -ClaudeOnly *>$null
$before = @(Get-ChildItem (Join-Path $homeA 'skills') -Directory -ErrorAction SilentlyContinue).Count

# ...then let a DIFFERENT copy run its uninstall against the same home.
& (Join-Path $copyB 'install.ps1') -ClaudeHome $homeA -ClaudeOnly -Remove *>$null
$after = @(Get-ChildItem (Join-Path $homeA 'skills') -Directory -ErrorAction SilentlyContinue).Count

if ($before -gt 0 -and $after -eq $before) {
    Ok 'install: another copy''s uninstall leaves these links alone'
} else {
    Bad 'install: another copy''s uninstall leaves these links alone' `
        "had $before links, $after remain - an unrelated uninstall deleted them"
}

# And its own uninstall must still work, or the guard is too strong.
& (Join-Path $Root 'install.ps1') -ClaudeHome $homeA -ClaudeOnly -Remove *>$null
$own = @(Get-ChildItem (Join-Path $homeA 'skills') -Directory -ErrorAction SilentlyContinue).Count
if ($own -eq 0) { Ok 'install: a copy can still remove its own links' }
else { Bad 'install: a copy can still remove its own links' "$own links left after removing with the owning copy" }

# The silent one, and it happened for real: a link pointing at ANOTHER copy was
# reported as "already linked", so re-running the installer said everything was
# fine while both agents kept loading a stale snapshot. Nine of ten skills sat
# like that for a day. A stale link and a good one are indistinguishable until
# somebody resolves the target.
$homeC = Join-Path $sandbox 'agentHomeC'
New-Item -ItemType Directory -Path (Join-Path $homeC 'skills') -Force | Out-Null
cmd /c mklink /J "$(Join-Path $homeC 'skills\cyberwise')" "$(Join-Path $copyB 'skills\cyberwise')" | Out-Null

# Get-AllOutput, not Get-Console: the mismatch is a Write-Warning, and warnings
# are stream 3. Capturing only 6>&1 2>&1 misses it and fails this on the wrong
# grounds - which it did, first run.
$stale = Get-AllOutput { & (Join-Path $Root 'install.ps1') -ClaudeHome $homeC -ClaudeOnly }
$staleTarget = [string]@((Get-Item -LiteralPath (Join-Path $homeC 'skills\cyberwise') -Force).Target)[0]
$problems = @(
    if ($stale -match 'already linked: cyberwise\b') { 'a link to another copy was reported as already linked' }
    if ($stale -notmatch 'points at another copy')   { 'nothing said the link belongs to a different copy' }
    if ($stale -notmatch '-Relink')                  { 'the report does not say how to fix it' }
    # Reporting is the whole point: repointing somebody's links unasked is not
    # this script's decision.
    if ($staleTarget -notmatch [regex]::Escape($copyB)) { 'the link was repointed without -Relink being passed' }
)
if ($problems) { Bad 'install: a link pointing at another copy is reported, not called healthy' ($problems -join "`n") }
else           { Ok  'install: a link pointing at another copy is reported, not called healthy' }

# ...and -Relink must actually move it, or the advice above is a dead end.
& (Join-Path $Root 'install.ps1') -ClaudeHome $homeC -ClaudeOnly -Relink *>$null
$relinked = [string]@((Get-Item -LiteralPath (Join-Path $homeC 'skills\cyberwise') -Force).Target)[0]
if ($relinked -eq (Join-Path $Root 'skills\cyberwise')) { Ok 'install: -Relink repoints a link at this copy' }
else { Bad 'install: -Relink repoints a link at this copy' "still points at $relinked" }

# ============================================================== watcher ======
#
# Several independent things can start a watcher - the tray, a logon Run entry,
# a scheduled task, a person at a prompt - and none knows about the others.
# "Check, then start" is a race between any two, and losing it is quiet: two
# watchers interleaving session CSVs in one folder.

if ($Quick) {
    Skip 'watcher: only one runs per output folder' '-Quick was passed'
} else {
    $watchTool = Join-Path $Root 'skills\cyberwise-crashes\tools\Watch-Crashes.ps1'
    $wdirA = Join-Path $sandbox 'watchA'
    $wdirB = Join-Path $sandbox 'watchB'

    function Start-TestWatcher {
        param([string]$D)
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList `
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$watchTool`"", '-Dir', "`"$D`""
    }
    function Count-TestWatchers {
        param([string]$Tag)
        @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
          Where-Object { $_.CommandLine -like "*$Tag*" }).Count
    }

    Start-TestWatcher $wdirA; Start-TestWatcher $wdirA
    Start-Sleep -Seconds 4
    $a = Count-TestWatchers 'watchA'
    if ($a -eq 1) { Ok 'watcher: a second launch for the same folder exits' }
    else { Bad 'watcher: a second launch for the same folder exits' "$a watchers are running against one folder" }

    # Keyed on the folder, not globally, so two game installs each get one.
    Start-TestWatcher $wdirB
    Start-Sleep -Seconds 3
    $b = Count-TestWatchers 'watchB'
    if ($b -eq 1) { Ok 'watcher: a different folder still gets its own watcher' }
    else { Bad 'watcher: a different folder still gets its own watcher' "$b watchers for the second folder" }

    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*watchA*' -or $_.CommandLine -like '*watchB*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

# ================================================================== tray =====
#
# --- the post-mortem capture races the game's own write ----------------------
# The game writes CrashInfo.json and exits; the watcher notices the process is
# gone and reads it, which can land between create and flush. Two 0-byte
# captures were saved that way on 2026-09-13 - filed as crashes, containing
# nothing, and counted in the corpus as though they were evidence.
#
# Save-PostMortem is script-scoped inside the watcher loop, so it is lifted out
# by name and run against a sandbox. That is a real invocation, not a text match.

$wcSrc  = Get-Content -LiteralPath (Join-Path $Root 'skills\cyberwise-crashes\tools\Watch-Crashes.ps1') -Raw
$wcFunc = [regex]::Match($wcSrc, '(?s)function\s+Save-PostMortem\s*\{.*?\n\}').Value

if (-not $wcFunc) {
    Skip 'watcher: an empty post-mortem is refused, not filed as a crash' 'could not isolate Save-PostMortem'
} else {
    $pmDir  = Join-Path $sandbox 'postmortem'
    New-Item -ItemType Directory -Path $pmDir -Force | Out-Null

    $runPm = {
        param($SrcFile, $Func, $Dir)
        $ciPath   = $SrcFile
        $crashDir = Join-Path $Dir 'crashinfo'
        $seenFile = Join-Path $Dir 'seen.txt'
        . ([scriptblock]::Create($Func))
        Save-PostMortem
    }

    # 1. empty file - the observed failure
    $empty = Join-Path $pmDir 'empty.json'
    New-Item -ItemType File -Path $empty -Force | Out-Null
    $d1 = Join-Path $pmDir 'run1'; New-Item -ItemType Directory -Path $d1 -Force | Out-Null
    $r1 = & $runPm $empty $wcFunc $d1
    $saved1 = @(Get-ChildItem (Join-Path $d1 'crashinfo') -Filter *.json -ErrorAction SilentlyContinue)
    if ($saved1.Count -eq 0 -and "$r1" -match 'unreadable') {
        Ok 'watcher: an empty post-mortem is refused, not filed as a crash'
    } else {
        Bad 'watcher: an empty post-mortem is refused, not filed as a crash' `
            "saved $($saved1.Count) file(s); returned '$r1'"
    }

    # 2. a REAL post-mortem still captures - the fix must not close the door
    $good = Join-Path $pmDir 'good.json'
    @'
{"RootType":"gameTelemetryPostMortemContainer","Data":{"postMortem":{
"crashVisitId":"abcdef12-0000-0000-0000-000000000000","timeCrash":"2026-09-14T01:02:03Z",
"district":"Kabuki","isOom":false,"sessionLength":123.0,"location":{"X":1.0,"Y":2.0,"Z":3.0}}}}
'@ | Set-Content -LiteralPath $good -Encoding UTF8
    $d2 = Join-Path $pmDir 'run2'; New-Item -ItemType Directory -Path $d2 -Force | Out-Null
    $r2 = & $runPm $good $wcFunc $d2
    $saved2 = @(Get-ChildItem (Join-Path $d2 'crashinfo') -Filter *.json -ErrorAction SilentlyContinue)
    if ($saved2.Count -eq 1 -and "$r2" -match 'CRASH') {
        Ok 'watcher: a valid post-mortem is still captured and summarised'
    } else {
        Bad 'watcher: a valid post-mortem is still captured and summarised' `
            "saved $($saved2.Count) file(s); returned '$r2'"
    }

    # 3. and the dedupe still holds, so a clean quit does not re-file it
    $r3 = & $runPm $good $wcFunc $d2
    $saved3 = @(Get-ChildItem (Join-Path $d2 'crashinfo') -Filter *.json -ErrorAction SilentlyContinue)
    if ($saved3.Count -eq 1 -and "$r3" -match 'already on file') {
        Ok 'watcher: the same post-mortem is not filed twice'
    } else {
        Bad 'watcher: the same post-mortem is not filed twice' "now $($saved3.Count) file(s); returned '$r3'"
    }
}

# The tray app is the only compiled thing here, and it is what a non-technical
# user actually touches. Building it in the suite catches a C# break that no
# PowerShell test would, and --selftest exercises the detection paths end to end
# without needing anyone to look at a tray menu.

$csc = @(
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe')
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

if ($Quick) {
    Skip 'tray: builds and self-reports' '-Quick was passed'
} elseif (-not $csc) {
    Skip 'tray: builds and self-reports' 'no .NET Framework C# compiler on this machine'
} else {
    $trayOut = Join-Path $sandbox 'traybin'
    $build   = Join-Path $Root 'app\build.ps1'
    $buildLog = Get-Console { & $build -OutDir $trayOut }
    $trayExe = Join-Path $trayOut 'CyberwiseTray.exe'

    if (-not (Test-Path -LiteralPath $trayExe)) {
        Bad 'tray: builds' $buildLog
    } else {
        Ok 'tray: builds'

        # Windows shows FileDescription - not the filename - in taskbar settings
        # and Task Manager. Without the version resource it reads as
        # "CyberwiseTray.exe", which looks like something that installed itself.
        $desc = (Get-Item -LiteralPath $trayExe).VersionInfo.FileDescription
        if ($desc -eq 'Cyberwise') { Ok 'tray: the exe identifies itself as Cyberwise' }
        else { Bad 'tray: the exe identifies itself as Cyberwise' "FileDescription is '$desc'" }

        # A /target:winexe does NOT block the shell - `& $exe` returns immediately
        # and its console output cannot be piped, because AttachConsole writes to
        # the console buffer rather than to a redirectable stdout that PowerShell
        # is capturing. Start-Process -Wait with an explicit redirect gets both
        # the ordering and the text.
        $stFile = Join-Path $sandbox 'selftest.txt'
        Start-Process -FilePath $trayExe -ArgumentList '--selftest' -NoNewWindow -Wait `
            -RedirectStandardOutput $stFile
        $st = if (Test-Path -LiteralPath $stFile) { Get-Content -LiteralPath $stFile -Raw } else { '' }
        $problems = @(
            if ($st -notmatch '(?m)^\s*game root\s*:')      { 'self-test does not report a game root' }
            if ($st -notmatch '(?m)^\s*watcher\s*:')        { 'self-test does not report watcher state' }
            if ($st -notmatch '(?m)^\s*start at logon\s*:') { 'self-test does not report the autostart setting' }
            if ($st -notmatch '(?m)^\s*crashes\s*:')        { 'self-test does not report a crash count' }
        )
        if ($problems) { Bad 'tray: --selftest reports the fields support needs' ($problems -join "`n") }
        else           { Ok  'tray: --selftest reports the fields support needs' }

        # Recording is ONE thing to the user, and the self-test has to say which
        # of its three states it is in. "off" and "full" are easy; "partial" is
        # the one that used to hide - recording happily with no debugger, so
        # every crash lands with no stack and nothing says why.
        $catcherProblems = @(
            if ($st -notmatch '(?m)^\s*catcher script\s*:') { 'self-test does not report the catcher script' }
            if ($st -notmatch '(?m)^\s*cdb\s*:')            { 'self-test does not report whether cdb is present' }
            if ($st -notmatch '(?m)^\s*catcher host\s*:')   { 'self-test does not report the catcher host process' }
            if ($st -notmatch '(?m)^\s*game debugged\s*:')  { 'self-test does not report whether a debugger is attached' }
            if ($st -notmatch '(?m)^\s*recording\s*:\s*(off|full|partial)') { 'self-test does not report a recording state of off/full/partial' }
        )
        if ($catcherProblems) { Bad 'tray: --selftest reports one recording state, and both halves behind it' ($catcherProblems -join "`n") }
        else                  { Ok  'tray: --selftest reports one recording state, and both halves behind it' }

        # LIVENESS MUST BE MEASURED ON THE DEBUGGEE, NOT A HOST PROCESS.
        #
        # The PowerShell host and cdb die independently. Measured 2026-09-14:
        # the host was gone while cdb stayed attached and recording, and the
        # tray reported "not armed" over a fully instrumented game. The inverse
        # also happened - a host-shaped string in an unrelated command line read
        # as armed. Both are answered by asking the OS about the game.
        if ($st -match '(?m)^\s*game debugged\s*:\s*(yes|no)\s*$') {
            Ok 'tray: debugger presence is read from the game, not inferred from a host'
        } else {
            Bad 'tray: debugger presence is read from the game, not inferred from a host' 'no game-debugged line in the self-test'
        }

        # A Run entry holds an absolute path, and a moved folder breaks logon
        # startup with no error anywhere. The app has to notice that itself, or
        # it is one more thing failing quietly.
        $runK = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        $probe = 'CyberwiseTestAutostart'
        try {
            Set-ItemProperty -Path $runK -Name $probe -Value '"C:\definitely\not\here\CyberwiseTray.exe"'
            $stale = Join-Path $sandbox 'stale.txt'
            Start-Process -FilePath $trayExe -ArgumentList '--selftest', '--run-value', $probe `
                -NoNewWindow -Wait -RedirectStandardOutput $stale
            $staleTxt = if (Test-Path -LiteralPath $stale) { Get-Content -LiteralPath $stale -Raw } else { '' }
            if ($staleTxt -match 'WARNING') { Ok 'tray: a stale logon path is reported, not ignored' }
            else { Bad 'tray: a stale logon path is reported, not ignored' "no warning for a missing target:`n$staleTxt" }
        } finally {
            Remove-ItemProperty -Path $runK -Name $probe -ErrorAction SilentlyContinue
        }

        # The icon cannot be judged from source, but it CAN be checked for the
        # one failure that matters mechanically: rendering nothing at all.
        $png = Join-Path $sandbox 'icon.png'
        Start-Process -FilePath $trayExe -ArgumentList '--icon-preview', "`"$png`"" -NoNewWindow -Wait
        if (-not (Test-Path -LiteralPath $png)) {
            Bad 'tray: the icon renders' 'no preview file was produced'
        } else {
            Add-Type -AssemblyName System.Drawing
            $img = [System.Drawing.Image]::FromFile($png)
            try {
                # Sample the middle of the first state swatch; a blank render
                # would leave the background colour everywhere.
                $distinct = @{}
                for ($x = 60; $x -lt 150; $x += 3) {
                    for ($y = 40; $y -lt 130; $y += 3) { $distinct[$img.GetPixel($x, $y).ToArgb()] = 1 }
                }
                if ($distinct.Count -ge 5) { Ok 'tray: the icon renders more than a flat swatch' }
                else { Bad 'tray: the icon renders more than a flat swatch' "only $($distinct.Count) distinct colours in the sampled area" }
            } finally { $img.Dispose() }
        }

        # "Copy crash summary" is there so somebody can paste it into a help
        # channel, and Discord refuses a message over 2000 characters outright.
        # A summary that runs long therefore does not arrive short - it does not
        # arrive, and the person retypes it by hand while already stuck.
        #
        # Testing this means calling the real Paste.Fit, which is why it is a
        # public class rather than a private helper. Loading a Framework 4.8
        # assembly into pwsh (which runs on .NET 8) is not reliable, so instead a
        # tiny harness is compiled TOGETHER WITH the shipped source by the same
        # csc, with /main: choosing the entry point. What runs is the code that
        # ships, not a copy of it.
        $harnessSrc = Join-Path $sandbox 'FitHarness.cs'
        Set-Content -LiteralPath $harnessSrc -Encoding UTF8 -Value @'
using System;
using System.Text;
using Cyberwise;

internal static class FitHarness
{
    private static void Main()
    {
        var sb = new StringBuilder();
        sb.AppendLine("Cyberpunk 2077 crash summary");
        for (int i = 0; i < 20; i++) sb.AppendLine("  crash " + i + " " + new string('x', 200));
        string big = Paste.Fit(sb.ToString(), Paste.DiscordLimit);

        Console.WriteLine("LEN=" + big.Length);
        Console.WriteLine("HEADER=" + (big.StartsWith("Cyberpunk 2077 crash summary") ? "kept" : "lost"));
        Console.WriteLine("NEWEST=" + (big.Contains("crash 0 ") ? "kept" : "lost"));
        Console.WriteLine("OLDEST=" + (big.Contains("crash 19 ") ? "kept" : "dropped"));
        Console.WriteLine("SAIDSO=" + (big.Contains("more line(s)") ? "yes" : "no"));

        string small = "Cyberpunk 2077 crash summary" + Environment.NewLine + "crashes recorded: 0";
        Console.WriteLine("SHORT=" + (Paste.Fit(small, Paste.DiscordLimit) == small ? "untouched" : "mangled"));

        string oneLine = new string('y', 5000);
        Console.WriteLine("ONELINE=" + Paste.Fit(oneLine, Paste.DiscordLimit).Length);
    }
}
'@
        $fitExe = Join-Path $sandbox 'FitHarness.exe'
        $traySrc = Join-Path $Root 'app\CyberwiseTray.cs'
        & $csc /nologo /target:exe /main:FitHarness /out:"$fitExe" `
            /r:System.dll /r:System.Core.dll /r:System.Drawing.dll `
            /r:System.Windows.Forms.dll /r:System.Management.dll `
            "$harnessSrc" "$traySrc" 2>&1 | Out-Null

        if (-not (Test-Path -LiteralPath $fitExe)) {
            Bad 'tray: a pasted crash summary fits a Discord message' 'the harness would not compile against the shipped source'
        } else {
            $fitFile = Join-Path $sandbox 'fit.txt'
            Start-Process -FilePath $fitExe -NoNewWindow -Wait -RedirectStandardOutput $fitFile
            $fit = @{}
            foreach ($line in (Get-Content -LiteralPath $fitFile)) {
                if ($line -match '^(\w+)=(.*)$') { $fit[$matches[1]] = $matches[2] }
            }
            $problems = @(
                if ([int]$fit['LEN'] -gt 2000)   { "a 4KB summary came back at $($fit['LEN']) characters - Discord would refuse it" }
                if ($fit['HEADER'] -ne 'kept')   { 'the header line was trimmed away, so the paste no longer says what it is' }
                if ($fit['NEWEST'] -ne 'kept')   { 'the newest crash was dropped - trimming took from the wrong end' }
                if ($fit['OLDEST'] -ne 'dropped'){ 'nothing was actually dropped, so the length above is a coincidence' }
                if ($fit['SAIDSO'] -ne 'yes')    { 'it trimmed silently, so the reader believes they pasted everything' }
                if ($fit['SHORT'] -ne 'untouched') { 'a summary that already fits was rewritten anyway' }
                if ([int]$fit['ONELINE'] -gt 2000) { "a single 5000-character line came back at $($fit['ONELINE'])" }
            )
            if ($problems) { Bad 'tray: a pasted crash summary fits a Discord message' ($problems -join "`n") }
            else           { Ok  'tray: a pasted crash summary fits a Discord message' }
        }
    }
}

# ================================================================ page fit ===
#
# The trap this guards: scrollHeight has the viewport as its floor, so
# DocHeight == ViewHeight only means "not taller than the viewport". A tool that
# reads equality as "fits" calls every page a pass.

# Same discovery list the tool itself uses - Edge counts, and on a stock Windows
# box it is the only one present.
$browser = @(
    "$env:ProgramFiles\Google\Chrome\Application\chrome.exe"
    "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe"
    "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
    "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe"
    "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

if ($Quick) {
    Skip 'page fit: headless browser checks' '-Quick was passed'
} elseif (-not $browser) {
    Skip 'page fit: a too-tall page is reported as not fitting' 'no Chromium browser found - headless measurement unavailable'
} else {
    $tall  = Join-Path $sandbox 'tall.html'
    $short = Join-Path $sandbox 'short.html'
    Set-Content -LiteralPath $tall  '<title>tall</title><body style="margin:0"><div style="height:4000px;background:#333"></div></body>'
    Set-Content -LiteralPath $short '<title>short</title><body style="margin:0"><div style="height:100px;background:#333"></div></body>'

    $rt = & $tools.PageFit -Path $tall  -Width 1200 -Height 800 2>&1 | Out-String
    $rs = & $tools.PageFit -Path $short -Width 1200 -Height 800 2>&1 | Out-String

    if ($rt -match '(?i)\bno\b|does not fit|overflow|too tall|FAIL') { Ok 'page fit: a 4000px page is reported as not fitting' }
    else { Bad 'page fit: a 4000px page is reported as not fitting' $rt }

    if ($rs -match '(?i)fits|\byes\b|OK') { Ok 'page fit: a short page is reported as fitting' }
    else { Bad 'page fit: a short page is reported as fitting' $rs }
}

# ================================================================= credits ====
#
# The credits page is the one report built to be SHOWN to people, which changes
# what counts as a bug. Two of the three assertions below are about honesty
# rather than crashes: a headline number that flatters, and a mod list that
# repeats itself, both look like carelessness to a reader who cannot check.

$credTool = Join-Path $Root 'skills\cyberwise-reports\tools\New-ModCredits.ps1'
$cStage   = Join-Path $sandbox 'creditstaging'
New-Item -ItemType Directory -Path $cStage -Force | Out-Null

# Two staging folders, ONE Nexus id: a FOMOD installed twice with different
# options. This is the shape that made a real run print "Preem Fixes" four
# times and claim 798 mods when it had 715.
foreach ($f in 'Preem Fixes-1111-1-0-1700000000', 'Preem Fixes-1111-1-1-1700000001',
               'Second Thing-3333-2-0-1700000002', 'Naughty Bits-2222-1-0-1700000003',
               'Hand Made Thing') {
    New-Item -ItemType Directory -Path (Join-Path $cStage $f) -Force | Out-Null
}

$cCache = Join-Path $sandbox 'credit-cache.json'
Set-Content -LiteralPath $cCache -Encoding UTF8 -Value (@{
    '1111' = @{ name = 'Preem Fixes';  author = 'Alice'; adult = $false }
    '3333' = @{ name = 'Second Thing'; author = 'Alice'; adult = $false }
    '2222' = @{ name = 'Naughty Bits'; author = 'Bob';   adult = $true  }
} | ConvertTo-Json -Depth 5)

$cHtml = Join-Path $sandbox 'credits.html'
$cMd   = Join-Path $sandbox 'credits.md'
$cOut  = Get-AllOutput { & $credTool -StagingRoot $cStage -CachePath $cCache -Html $cHtml -Md $cMd }
$cHtmlText = Get-Content -LiteralPath $cHtml -Raw

# Alice has two DISTINCT mods across three folders. Count the occurrences of the
# duplicated title rather than just looking for it - "present" was true before
# the dedupe too.
$preemCount = ([regex]::Matches($cHtmlText, 'Preem Fixes')).Count
$cProblems = @(
    if ($preemCount -ne 1) { "one mod installed as two folders is listed $preemCount times, not once" }
    # Three folders, two ids, plus the un-idd folder = 3 distinct, not 4.
    if ($cHtmlText -notmatch '<b>3</b>') { 'the headline count counts staging folders, not mods' }
    if ($cOut -notmatch '(?i)798|staged folders') { 'the folder count is not reported alongside the mod count' }
)
if ($cProblems) { Bad 'credits: one mod installed twice is one credit' ($cProblems -join "`n") }
else            { Ok  'credits: one mod installed twice is one credit' }

# Adult mods are omitted by DEFAULT - this page gets shown on streams - but the
# count is printed, because silently dropping somebody from a credits list is
# its own unkindness.
$cAdult = @(
    if ($cHtmlText -match 'Naughty Bits') { 'an adult mod is on the page without -ShowAdult' }
    if ($cHtmlText -match '\bBob\b')      { 'an adult-only author is credited without -ShowAdult' }
    if ($cOut -notmatch '(?i)1 adult mod') { 'the omitted count was not printed' }
)
if ($cAdult) { Bad 'credits: adult mods are omitted by default, and the omission is stated' ($cAdult -join "`n") }
else         { Ok  'credits: adult mods are omitted by default, and the omission is stated' }

$cHtml2 = Join-Path $sandbox 'credits-adult.html'
$null = Get-AllOutput { & $credTool -StagingRoot $cStage -CachePath $cCache -Html $cHtml2 -ShowAdult }
if ((Get-Content -LiteralPath $cHtml2 -Raw) -match 'Naughty Bits') { Ok 'credits: -ShowAdult includes them' }
else { Bad 'credits: -ShowAdult includes them' 'the adult mod was still omitted' }

# Every HTML report here has a markdown twin, for a forum post or a Discord
# message where a web page is useless. It has to carry the same facts.
$cMdText = Get-Content -LiteralPath $cMd -Raw
$cMdBad = @(
    if ($cMdText -notmatch '(?m)^\*\*Alice\*\*') { 'the markdown does not credit the author' }
    if (([regex]::Matches($cMdText, 'Preem Fixes')).Count -ne 1) { 'the markdown repeats a deduplicated mod' }
    if ($cMdText -match 'Naughty Bits') { 'the markdown includes an adult mod the HTML omitted' }
)
if ($cMdBad) { Bad 'credits: the markdown variant carries the same facts' ($cMdBad -join "`n") }
else         { Ok  'credits: the markdown variant carries the same facts' }

# A staging root the cache knows nothing about. Every mod is unattributed, so
# the roll is empty - which looks exactly like a broken tool unless the page
# says which of the two it is.
$cEmptyHtml = Join-Path $sandbox 'credits-empty.html'
$null = Get-AllOutput { & $credTool -StagingRoot $cStage -CachePath (Join-Path $sandbox 'no-such-cache.json') -Html $cEmptyHtml }
$cEmptyText = Get-Content -LiteralPath $cEmptyHtml -Raw
$cEmptyBad = @(
    if ($cEmptyText -notmatch '(?i)no authors on record') { 'an empty credits roll does not say why it is empty' }
    if ($cEmptyText -notmatch 'New-ModManifest')          { 'it does not name the tool that would fill it in' }
)
if ($cEmptyBad) { Bad 'credits: an unenriched install says so instead of rendering nothing' ($cEmptyBad -join "`n") }
else            { Ok  'credits: an unenriched install says so instead of rendering nothing' }

# ================================================================ anatomy ====
#
# The anatomy report rests on one distinction: a hash the base-game table knows
# is an OVERRIDE, one it does not is a mod-authored asset. Get that backwards
# and every number on the page inverts - a content pack reads as a mod that
# rewrites half the game.
#
# It runs against a HAND-BUILT index rather than the vendored 11 MB table. Two
# reasons: the suite must pass in a checkout that has not fetched the data, and
# the mutation harness runs this file thirty times, where a 30-second table load
# becomes a quarter of an hour. It also means the CWPX1 reader is tested against
# bytes written from the format spec rather than against itself.

function New-FixtureIndex {
    param([string] $Path, [string[]] $Paths, [int] $BlockSize = 4)

    $body = New-Object System.IO.MemoryStream
    $bw   = New-Object System.IO.BinaryWriter($body)
    $blockOffsets = New-Object System.Collections.Generic.List[uint32]
    $prev = $null
    for ($i = 0; $i -lt $Paths.Count; $i++) {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Paths[$i])
        if ($i % $BlockSize -eq 0) {
            $blockOffsets.Add([uint32]$body.Position)
            $bw.Write([uint16]$bytes.Length)
            $bw.Write($bytes)
        } else {
            # Shared prefix with the previous entry, capped at 255 - the field is
            # one byte, which is the whole reason paths are stored in order.
            $shared = 0
            $max = [math]::Min([math]::Min($prev.Length, $bytes.Length), 255)
            while ($shared -lt $max -and $prev[$shared] -eq $bytes[$shared]) { $shared++ }
            $bw.Write([byte]$shared)
            $bw.Write([uint16]($bytes.Length - $shared))
            $bw.Write($bytes, $shared, $bytes.Length - $shared)
        }
        $prev = $bytes
    }
    $bw.Flush()
    $bodyBytes = $body.ToArray()

    # Hashes are stored SIGNED and sorted signed, because the upstream table came
    # out of SQLite, which has no unsigned 64-bit integer.
    $rows = @()
    for ($i = 0; $i -lt $Paths.Count; $i++) {
        $h = Get-ResourceHash $Paths[$i]
        $rows += [pscustomobject]@{ Signed = [BitConverter]::ToInt64([BitConverter]::GetBytes($h), 0); Ordinal = $i }
    }
    $rows = @($rows | Sort-Object Signed)

    $hashBytes = New-Object byte[] ($rows.Count * 12)
    for ($i = 0; $i -lt $rows.Count; $i++) {
        [Array]::Copy([BitConverter]::GetBytes([int64]$rows[$i].Signed), 0, $hashBytes, $i * 12, 8)
        [Array]::Copy([BitConverter]::GetBytes([uint32]$rows[$i].Ordinal), 0, $hashBytes, $i * 12 + 8, 4)
    }
    $blkBytes = New-Object byte[] ($blockOffsets.Count * 4)
    for ($i = 0; $i -lt $blockOffsets.Count; $i++) {
        [Array]::Copy([BitConverter]::GetBytes([uint32]$blockOffsets[$i]), 0, $blkBytes, $i * 4, 4)
    }

    $hashOff = 37
    $blkOff  = $hashOff + $hashBytes.Length
    $bodyOff = $blkOff + $blkBytes.Length

    $out = New-Object System.IO.MemoryStream
    $ow  = New-Object System.IO.BinaryWriter($out)
    $ow.Write([Text.Encoding]::ASCII.GetBytes('CWPX1'))
    $ow.Write([uint32]$Paths.Count)
    $ow.Write([uint32]$BlockSize)
    $ow.Write([uint32]$hashOff);  $ow.Write([uint32]$hashBytes.Length)
    $ow.Write([uint32]$blkOff);   $ow.Write([uint32]$blkBytes.Length)
    $ow.Write([uint32]$bodyOff);  $ow.Write([uint32]$bodyBytes.Length)
    $ow.Write($hashBytes); $ow.Write($blkBytes); $ow.Write($bodyBytes)
    $ow.Flush()

    # The vendored file is raw-deflated and the tool inflates it to a cache keyed
    # on write time. Writing it any other way would test a path nothing uses.
    $fs = [IO.File]::Create($Path)
    $ds = New-Object IO.Compression.DeflateStream($fs, [IO.Compression.CompressionMode]::Compress)
    try { $ds.Write($out.ToArray(), 0, [int]$out.Length) } finally { $ds.Dispose(); $fs.Dispose() }
}

$anatomyTool = Join-Path $Root 'skills\cyberwise-reports\tools\New-ArchiveAnatomy.ps1'
$anGame = Join-Path $sandbox 'anatomygame'
$anMod  = Join-Path $anGame 'archive\pc\mod'
New-Item -ItemType Directory -Path (Join-Path $anGame 'bin\x64') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $anGame 'bin\x64\Cyberpunk2077.exe') 'stub' -NoNewline
New-Item -ItemType Directory -Path $anMod -Force | Out-Null

# Paths in body order, with a shared-prefix run so the block walk has something
# to rebuild - a set of unrelated strings would pass even a broken decoder.
$anPaths = @(
    'base\characters\common\skin\face\microdetail_d.xbm'
    'base\characters\common\skin\face\microdetail_n.xbm'
    'base\gameplay\static_data\database\quest.tweak'
    'base\worlds\03_night_city\sector_a.streamingsector'
    'base\worlds\03_night_city\sector_b.streamingsector'
    'engine\materials\defaults\default.sp'
)
$anIndex = Join-Path $sandbox 'fixture-paths.cwpx'
. $resolver
New-FixtureIndex -Path $anIndex -Paths $anPaths

$vanilla = @($anPaths | ForEach-Object { Get-ResourceHash $_ })
# Hashes of paths no base game ever shipped: the mod-authored side of the
# distinction, and the reason "unresolved" must not be read as "unknown".
$modmade = @(
    Get-ResourceHash 'custom\mymod\jacket.mesh'
    Get-ResourceHash 'custom\mymod\jacket.xbm'
    Get-ResourceHash 'custom\mymod\jacket.app'
)

# top.archive wins everything it shares; bottom.archive ships only files top also
# ships, so nothing of it survives; solo.archive shares nothing with either.
New-FixtureArchive -Path (Join-Path $anMod 'top.archive')    -Hashes ($vanilla[0..3] + $modmade)
New-FixtureArchive -Path (Join-Path $anMod 'bottom.archive') -Hashes ($vanilla[0..1])
New-FixtureArchive -Path (Join-Path $anMod 'solo.archive')   -Hashes ($vanilla[4..5])
Set-Content -LiteralPath (Join-Path $anMod 'modlist.txt') "top.archive`nbottom.archive`nsolo.archive`n" -NoNewline

$anHtml = Join-Path $sandbox 'anatomy.html'
$anMd   = Join-Path $sandbox 'anatomy.md'
$anOut  = Get-AllOutput { & $anatomyTool -GameRoot $anGame -IndexPath $anIndex -Html $anHtml -Md $anMd -SkipRedmod }
$anHtmlText = Get-Content -LiteralPath $anHtml -Raw
$anMdText   = Get-Content -LiteralPath $anMd -Raw

# 4+2+2 vanilla overrides, 3 mod-authored, 11 files, 9 distinct resources.
$anBad = @(
    if ($anOut -notmatch '11 files across 3 archives')  { 'the file total is wrong' }
    if ($anOut -notmatch '8 replace a base-game file')  { 'the override count is wrong - replace/add is the whole report' }
    if ($anOut -notmatch '3 are new')                   { 'mod-authored assets were not counted as new' }
    if ($anOut -notmatch '9 distinct resources')        { 'overlapping claims were not collapsed into one resource' }
)
if ($anBad) { Bad 'anatomy: it tells a replaced file from an added one' ($anBad -join "`n") }
else        { Ok  'anatomy: it tells a replaced file from an added one' }

# The breakdown is what makes the numbers mean anything - it has to name real
# areas and extensions rather than hashes.
$anGroup = @(
    if ($anHtmlText -notmatch 'base\\characters')  { 'the area breakdown does not name base\characters' }
    if ($anHtmlText -notmatch 'base\\worlds')      { 'the area breakdown does not name base\worlds' }
    if ($anHtmlText -notmatch '\.streamingsector') { 'the type breakdown does not name .streamingsector' }
    # Mod-authored paths are unknown by definition, so they must not appear in a
    # breakdown that claims to describe the base game.
    if ($anHtmlText -match 'mymod')                { 'a mod-authored path was counted as a vanilla area' }
)
if ($anGroup) { Bad 'anatomy: the breakdown names real areas and types' ($anGroup -join "`n") }
else          { Ok  'anatomy: the breakdown names real areas and types' }

# bottom.archive ships two files and loses both; solo.archive shares nothing and
# must not be reported as losing anything.
$anLoss = @(
    if ($anOut -notmatch '1 archive\(s\) fully eclipsed') { 'an archive whose every file loses was not reported as eclipsed' }
    if ($anHtmlText -notmatch 'bottom\.archive')          { 'the losing archive is not on the page' }
    if ($anMdText -notmatch 'bottom\.archive')            { 'the losing archive is not in the markdown' }
    if ($anHtmlText -match 'solo\.archive</td><td class="num">[1-9]') { 'an uncontested archive was reported as losing files' }
)
if ($anLoss) { Bad 'anatomy: it names what loses, and only what loses' ($anLoss -join "`n") }
else         { Ok  'anatomy: it names what loses, and only what loses' }

$anMdBad = @(
    if ($anMdText -notmatch '(?m)^# Archive anatomy')   { 'the markdown has no title' }
    if ($anMdText -notmatch '\*\*8\*\* files replace')  { 'the markdown disagrees with the console on the override count' }
    if ($anMdText -notmatch '(?m)^\| Area of the game') { 'the markdown has no area table' }
)
if ($anMdBad) { Bad 'anatomy: the markdown variant carries the same numbers' ($anMdBad -join "`n") }
else          { Ok  'anatomy: the markdown variant carries the same numbers' }

# ============================================================ sitebuilder ====
#
# Two rules carry this whole tool, and the tests below are almost all about
# them.
#
# 1. DO NOT FLATTEN THE DOCUMENTS. The characters are written in four different
#    in-world formats, and a renderer that turns a form into a run-on paragraph
#    or a nested list into a flat one destroys what makes them worth publishing.
#
# 2. IDENTICAL MARKUP, DIFFERENT STYLESHEET. It is CSS Zen Garden: every
#    character page emits the same structure and a per-character theme owns the
#    look. The moment the builder starts emitting different HTML per character,
#    a theme can no longer be written blind, and that is the property worth
#    defending with a test rather than a comment.
#
# The third concern is that the output works when double-clicked: no fetch, no
# absolute paths, nothing from another host.

$mdTool   = Join-Path $Root 'skills\cyberwise-sitebuilder\tools\ConvertFrom-Markdown.ps1'
$siteTool = Join-Path $Root 'skills\cyberwise-sitebuilder\tools\New-CharacterSite.ps1'
. $mdTool

# --- the markdown subset ---------------------------------------------------

$mdSrc = @'
# Doc

Some **bold**, *italic*, and `a**b` in code. 5 < 6 & Q&A.

- one
- two
    - nested
- three

| Preset | Worn |
| --- | --- |
| `Phase 1` | a \| b |

An_underscored_name.archive survives.
'@
$mdOut = ConvertTo-Html -Markdown $mdSrc

$mdBad = @(
    if ($mdOut -notmatch '(?s)<li>two\s*<ul>') { 'a nested list was emitted beside its parent item, not inside it' }
    if ($mdOut -notmatch '<code>a\*\*b</code>') { 'emphasis was applied inside a code span' }
    if ($mdOut -notmatch '<strong>bold</strong>') { 'bold did not render' }
    if ($mdOut -notmatch '<em>italic</em>')       { 'italic did not render' }
    if ($mdOut -notmatch '5 &lt; 6 &amp; Q&amp;A') { 'HTML metacharacters were not escaped' }
    if ($mdOut -match '<script')                   { 'raw HTML passed through' }
    if ($mdOut -notmatch 'An_underscored_name\.archive') { 'underscores were treated as emphasis' }
    if ($mdOut -notmatch '<td>a \| b</td>')              { 'an escaped pipe did not survive as a table cell' }
)
if ($mdBad) { Bad 'sitebuilder: the markdown subset renders what these documents contain' ($mdBad -join "`n") }
else        { Ok  'sitebuilder: the markdown subset renders what these documents contain' }

# --- the documents keep their shape ----------------------------------------

$fieldSrc = @'
SUBJECT: VALERIE AURUM CLEMENS / ID NC770416
CODENAME: VALKYRIE
AKAS: "V", "GOLDEN CHILD"

Constant across every look: palest skin, the same nose,
mouth, ears and brows, which wraps mid sentence like prose.

REF AR-NA-CI-D07-INT-0442

He was assessed at level four and the finding was filed (L4//NO-EXT) without further comment on the matter.

[Interview ended prematurely, interviewee medically subdued]
'@
$fieldOut = ConvertTo-Html -Markdown $fieldSrc
$fieldBad = @(
    if ($fieldOut -notmatch 'NC770416<br>CODENAME') { 'a field block was joined into a run-on paragraph' }
    if ($fieldOut -notmatch 'VALKYRIE<br>AKAS')     { 'a field block was joined into a run-on paragraph' }
    # ...and the opposite error, which is just as bad: hard-wrapped prose must
    # NOT gain ragged line breaks. PowerShell's -match is case-insensitive by
    # default, which once made "Constant across every look:" read as a field.
    if ($fieldOut -match 'the same nose,<br>') { 'hard-wrapped prose was broken at the source line endings' }
    # A theme cannot ask what a line is, so the class list has to say.
    if ($fieldOut -notmatch '<p class="allcaps">REF AR-NA-CI-D07-INT-0442</p>') { 'a reference line was not marked as a stamp' }
    if ($fieldOut -notmatch '<span class="cls">L4//NO-EXT</span>')              { 'a classification marker was not tagged' }
    if ($fieldOut -notmatch '<span class="redact">Interview ended prematurely') { 'a redaction was not tagged' }
    # The field block is also all capitals, and it is a FORM, not a stamp -
    # tagging it .allcaps would take its line breaks away again.
    if ($fieldOut -match '<p class="allcaps">SUBJECT') { 'the opening field block was mistaken for a stamp line' }
)
if ($fieldBad) { Bad 'sitebuilder: a document keeps its own shape' ($fieldBad -join "`n") }
else           { Ok  'sitebuilder: a document keeps its own shape' }

# --- building a site -------------------------------------------------------

$siteSrc = Join-Path $sandbox 'chars'
$siteOut = Join-Path $sandbox 'site'
foreach ($who in 'valkyrie', 'venom') {
    New-Item -ItemType Directory -Path (Join-Path $siteSrc $who) -Force | Out-Null
}
Set-Content -LiteralPath (Join-Path $siteSrc 'valkyrie\Profile - Valkyrie.md') -Value @'
# DOSSIER "VALERIE AURUM CLEMENS" AR-NA-CI-D07

SUBJECT: VALERIE AURUM CLEMENS / ID NC770416
CODENAME: VALKYRIE
STATUS: TERMINATED WITH PREJUDICE

## BACKGROUND
- Born in Charter Hill
'@
Set-Content -LiteralPath (Join-Path $siteSrc 'valkyrie\Meta - Valkyrie.md') -Value @'
# Appearance
Gold everything.
'@
New-Item -ItemType Directory -Path (Join-Path $siteSrc 'venom\media') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $siteSrc 'venom\Profile - Venom.md') -Value @'
# Too Bad, Too Bad

I have a story for you, one long enough to be chosen as the directory line rather than a label.
'@
Set-Content -LiteralPath (Join-Path $siteSrc 'venom\media\one.png') -Value 'stub' -NoNewline
# A character with no theme of its own must still get a page.
New-Item -ItemType Directory -Path (Join-Path $siteSrc 'nobody') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $siteSrc 'nobody\Profile - Nobody.md') -Value @'
# Someone Undesigned

They have no theme file and no stylesheet named after them, and the site still has to hold them.
'@
# A PLAIN PROFILE, whose H1s are SECTIONS and not a title. This is what a real
# character document looks like when nobody set out to write a dossier, and it
# is the shape that broke: the builder took the first H1 as the document title,
# so the page was headlined "Appearance", the directory row said the same word,
# and - because the title is stripped from the body so it is not printed twice -
# a genuine section heading was silently deleted.
New-Item -ItemType Directory -Path (Join-Path $siteSrc 'sectioned') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $siteSrc 'sectioned\Profile - Sectioned.md') -Value @'
# Appearance

Tall, and never once photographed smiling.

# Backstory

Came down from the Badlands with nothing.

## The First Year

It did not go well.
'@

# A draft, which must not be published.
New-Item -ItemType Directory -Path (Join-Path $siteSrc '_wip') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $siteSrc '_wip\Profile - Wip.md') -Value '# Unfinished'

$siteLog = Get-AllOutput { & $siteTool -From $siteSrc -Out $siteOut -Title 'V of Night City' }
$index  = Get-Content -LiteralPath (Join-Path $siteOut 'index.html') -Raw
$valk   = Get-Content -LiteralPath (Join-Path $siteOut 'valkyrie.html') -Raw
$venom  = Get-Content -LiteralPath (Join-Path $siteOut 'venom.html') -Raw
$nobody = Get-Content -LiteralPath (Join-Path $siteOut 'nobody.html') -Raw
$sect   = Get-Content -LiteralPath (Join-Path $siteOut 'sectioned.html') -Raw

$siteBad = @(
    foreach ($f in 'index.html', 'valkyrie.html', 'venom.html', 'nobody.html', 'site.js',
                   'themes\_base.css', 'themes\index.css', 'themes\valkyrie.css', 'themes\default.css') {
        if (-not (Test-Path -LiteralPath (Join-Path $siteOut $f))) { "$f was not written" }
    }
    if ($index -notmatch 'href="valkyrie\.html"') { 'the index does not link to a character page' }
    if ($index -match '(?i)unfinished|_wip')      { 'a draft folder was published' }
    if ($valk -notmatch '(?i)Gold everything')    { 'the Meta document was dropped' }
    # The page headline IS the document's H1, so the body must not open with it
    # again - every page printed its own title twice.
    $valkBody = [regex]::Match($valk, '(?s)<div class="content">(.*?)</div>').Groups[1].Value
    if ($valkBody -match 'DOSSIER') { 'the document title is repeated inside the body' }
    foreach ($page in $index, $valk, $venom, $nobody) {
        if ($page -match '(?i)https?://(?!www\.w3\.org)') { 'the page loads something from another host' }
        if ($page -match '(?i)[a-z]:\\\\')                { 'an absolute Windows path leaked into the page' }
        if ($page -match "(?i)\\\\$([regex]::Escape($env:USERNAME))\b") { 'the Windows username leaked into the page' }
    }
)
if ($siteBad) { Bad 'sitebuilder: it writes a self-contained site and publishes only what it should' (($siteBad | Select-Object -Unique) -join "`n") }
else          { Ok  'sitebuilder: it writes a self-contained site and publishes only what it should' }

# --- a document with no title line -----------------------------------------
#
# BOTH HALVES MATTER, and fixing one by breaking the other is the easy mistake:
# a document whose H1s are sections must keep them, and a document that really
# does open with its own title must still have it lifted out of the body.
$titleBad = @(
    $sectBody = [regex]::Match($sect, '(?s)<div class="content">(.*?)</div>').Groups[1].Value
    # Not "Appearance": that is the first section, not what the document is.
    if ($sect -notmatch '<h1[^>]*>Sectioned</h1>') { 'a document with no title line was not headlined by its own name' }
    if ($sect -match '<h1[^>]*>Appearance</h1>')   { 'a section heading was promoted to the page headline' }
    # The deleted-heading half. This is the one that loses the user's writing.
    if ($sectBody -notmatch '(?i)>Appearance<')    { 'the first section heading was eaten as if it were a title' }
    if ($sectBody -notmatch '(?i)>Backstory<')     { 'a later section heading went missing' }
    # Themes style a BARE h1 as display type - up to 76px, uppercase. A body
    # section rendered as h1 comes out in that face, so the levels are pushed
    # down and the page keeps exactly one h1.
    if (@([regex]::Matches($sect, '<h1')).Count -ne 1) { "the page has $(@([regex]::Matches($sect, '<h1')).Count) h1 elements, not one" }
    if ($sectBody -match '<h1')                        { 'a body heading is still an h1 and will render as display type' }
    if ($sectBody -notmatch '<h2[^>]*>Appearance</h2>') { 'body headings were not pushed down a level' }
    # Nothing repeats the name back at the reader.
    if ($sect -match '(?s)<p class="eyebrow">\s*Sectioned\s*</p>') { 'the name is printed twice, as eyebrow and as headline' }
    if ($index -match '(?s)Sectioned<span class="doctitle">Sectioned<') { 'the directory row repeats the name as its own doc title' }

    # THE CONTROL: a document that DOES have one title line is untouched by all
    # of the above. Venom opens "# Too Bad, Too Bad" and must still be headlined
    # by it, still have it removed from the body, and still keep its eyebrow.
    $venomBody = [regex]::Match($venom, '(?s)<div class="content">(.*?)</div>').Groups[1].Value
    if ($venom -notmatch '<h1[^>]*>Too Bad, Too Bad</h1>') { 'a real document title stopped being the headline' }
    if ($venomBody -match 'Too Bad, Too Bad')              { 'a real document title is printed twice' }
    if ($venom -notmatch '<p class="eyebrow">Venom</p>')   { 'a titled document lost its eyebrow' }
)
if ($titleBad) { Bad 'sitebuilder: an H1 is a title only when it is the only one' (($titleBad | Select-Object -Unique) -join "`n") }
else           { Ok  'sitebuilder: an H1 is a title only when it is the only one' }

# --- the Zen Garden invariant ----------------------------------------------
#
# Same structure, different stylesheet. Compared as the SEQUENCE OF TAGS AND
# CLASSES with all text stripped: if two characters ever diverge structurally, a
# theme written against one of them silently misses elements on the other.

function Get-Skeleton {
    param([string] $Html)
    $body = [regex]::Match($Html, '(?s)<body.*?>(.*)</body>').Groups[1].Value
    # THE DOCUMENT ITSELF IS NOT PART OF THE CONTRACT. What goes inside .content
    # is whatever the author wrote - one character's file has tables and nested
    # lists, another is unbroken prose - so comparing that would only ever prove
    # the two documents are different, which is the point of the site. The
    # invariant is the SHELL around it, which is what a theme is written
    # against. Same reason the gallery is dropped: it is present exactly when
    # the character has images.
    $body = $body -replace '(?s)(<div class="content">).*?(</div>)', '$1$2'
    $body = $body -replace '(?s)<div class="gallery">.*?</div>', ''
    $tags = [regex]::Matches($body, '<(\w+)(?:[^>]*?\sclass="([^"]*)")?[^>]*>') |
            ForEach-Object { $_.Groups[1].Value + $(if ($_.Groups[2].Success) { '.' + $_.Groups[2].Value }) }
    # The character's own slug is in one class and legitimately differs.
    ($tags -join ' ') -replace 'is-\w+', 'is-X'
}
$skelValk  = Get-Skeleton $valk
$skelVenom = Get-Skeleton $venom

$zenBad = @(
    # Both must load the base sheet and their OWN theme, and they must differ.
    if ($valk  -notmatch 'themes/valkyrie\.css') { 'the dossier page does not load its own theme' }
    if ($venom -notmatch 'themes/venom\.css')    { 'the monologue page does not load its own theme' }
    if ($nobody -notmatch 'themes/default\.css') { 'an undesigned character did not fall back to the default theme' }
    foreach ($page in $valk, $venom, $nobody) {
        if ($page -notmatch 'themes/_base\.css') { 'a page does not load the base stylesheet' }
    }
    # Structure identical. The meta section is the one legitimate difference -
    # Valkyrie has a Meta document and Venom does not - so it is removed before
    # comparing rather than special-cased away.
    $a = $skelValk  -replace 'section\.meta.*?(?=footer)', ''
    $b = $skelVenom -replace 'section\.meta.*?(?=footer)', ''
    if ($a -ne $b) { "two characters emit different markup:`n  $a`n  $b" }
)
if ($zenBad) { Bad 'sitebuilder: identical markup, different stylesheet' (($zenBad | Select-Object -Unique) -join "`n") }
else         { Ok  'sitebuilder: identical markup, different stylesheet' }

# --- media is optional ------------------------------------------------------

$mediaBad = @(
    if ($venom -notmatch 'media/venom/one\.png') { 'a character with media did not get a gallery' }
    if (-not (Test-Path -LiteralPath (Join-Path $siteOut 'media\venom\one.png'))) { 'the image was referenced but never copied' }
    # The prototype was built for somebody with no images at all: a character
    # without media must not emit an empty <img>, which renders as a broken icon.
    if ($valk -match '<img(?![^>]*alt="">)') { 'a character with no media emitted an image tag' }
    if ($valk -notmatch 'class="gallery"' -and $valk -match 'class="gallery"') { 'unreachable' }
)
if ($mediaBad) { Bad 'sitebuilder: media is optional and its absence is not a broken image' ($mediaBad -join "`n") }
else           { Ok  'sitebuilder: media is optional and its absence is not a broken image' }

# ================================================================ anatomy ====
#
# The anatomy report rests on one distinction: a hash the base-game table knows
# is an OVERRIDE, one it does not is a mod-authored asset. Get that backwards
# and every number on the page inverts - a content pack reads as a mod that
# rewrites half the game.
#
# It runs against a HAND-BUILT index rather than the vendored 11 MB table. Two
# reasons: the suite must pass in a checkout that has not fetched the data, and
# the mutation harness runs this file thirty times, where a 30-second table load
# becomes a quarter of an hour. It also means the CWPX1 reader is tested against
# bytes written from the format spec rather than against itself.

function New-FixtureIndex {
    # -Unshipped: paths (also listed in -Paths) the table should mark as known
    # but NOT shipped. Any at all makes it a CWPX2 file; none keeps CWPX1, so
    # the older format stays exercised.
    param([string] $Path, [string[]] $Paths, [int] $BlockSize = 4, [string[]] $Unshipped = @())

    $body = New-Object System.IO.MemoryStream
    $bw   = New-Object System.IO.BinaryWriter($body)
    $blockOffsets = New-Object System.Collections.Generic.List[uint32]
    $prev = $null
    for ($i = 0; $i -lt $Paths.Count; $i++) {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Paths[$i])
        if ($i % $BlockSize -eq 0) {
            $blockOffsets.Add([uint32]$body.Position)
            $bw.Write([uint16]$bytes.Length)
            $bw.Write($bytes)
        } else {
            # Shared prefix with the previous entry, capped at 255 - the field is
            # one byte, which is the whole reason paths are stored in order.
            $shared = 0
            $max = [math]::Min([math]::Min($prev.Length, $bytes.Length), 255)
            while ($shared -lt $max -and $prev[$shared] -eq $bytes[$shared]) { $shared++ }
            $bw.Write([byte]$shared)
            $bw.Write([uint16]($bytes.Length - $shared))
            $bw.Write($bytes, $shared, $bytes.Length - $shared)
        }
        $prev = $bytes
    }
    $bw.Flush()
    $bodyBytes = $body.ToArray()

    # Hashes are stored SIGNED and sorted signed, because the upstream table came
    # out of SQLite, which has no unsigned 64-bit integer.
    $rows = @()
    for ($i = 0; $i -lt $Paths.Count; $i++) {
        $h = Get-ResourceHash $Paths[$i]
        $word = [uint32]$i
        if ($Unshipped -contains $Paths[$i]) { $word = $word -bor [uint32]2147483648 }
        $rows += [pscustomobject]@{ Signed = [BitConverter]::ToInt64([BitConverter]::GetBytes($h), 0); Ordinal = $word }
    }
    $rows = @($rows | Sort-Object Signed)

    $hashBytes = New-Object byte[] ($rows.Count * 12)
    for ($i = 0; $i -lt $rows.Count; $i++) {
        [Array]::Copy([BitConverter]::GetBytes([int64]$rows[$i].Signed), 0, $hashBytes, $i * 12, 8)
        [Array]::Copy([BitConverter]::GetBytes([uint32]$rows[$i].Ordinal), 0, $hashBytes, $i * 12 + 8, 4)
    }
    $blkBytes = New-Object byte[] ($blockOffsets.Count * 4)
    for ($i = 0; $i -lt $blockOffsets.Count; $i++) {
        [Array]::Copy([BitConverter]::GetBytes([uint32]$blockOffsets[$i]), 0, $blkBytes, $i * 4, 4)
    }

    $hashOff = 37
    $blkOff  = $hashOff + $hashBytes.Length
    $bodyOff = $blkOff + $blkBytes.Length

    $out = New-Object System.IO.MemoryStream
    $ow  = New-Object System.IO.BinaryWriter($out)
    $ow.Write([Text.Encoding]::ASCII.GetBytes($(if ($Unshipped.Count) { 'CWPX2' } else { 'CWPX1' })))
    $ow.Write([uint32]$Paths.Count)
    $ow.Write([uint32]$BlockSize)
    $ow.Write([uint32]$hashOff);  $ow.Write([uint32]$hashBytes.Length)
    $ow.Write([uint32]$blkOff);   $ow.Write([uint32]$blkBytes.Length)
    $ow.Write([uint32]$bodyOff);  $ow.Write([uint32]$bodyBytes.Length)
    $ow.Write($hashBytes); $ow.Write($blkBytes); $ow.Write($bodyBytes)
    $ow.Flush()

    # The vendored file is raw-deflated and the tool inflates it to a cache keyed
    # on write time. Writing it any other way would test a path nothing uses.
    $fs = [IO.File]::Create($Path)
    $ds = New-Object IO.Compression.DeflateStream($fs, [IO.Compression.CompressionMode]::Compress)
    try { $ds.Write($out.ToArray(), 0, [int]$out.Length) } finally { $ds.Dispose(); $fs.Dispose() }
}

$anatomyTool = Join-Path $Root 'skills\cyberwise-reports\tools\New-ArchiveAnatomy.ps1'
$anGame = Join-Path $sandbox 'anatomygame'
$anMod  = Join-Path $anGame 'archive\pc\mod'
New-Item -ItemType Directory -Path (Join-Path $anGame 'bin\x64') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $anGame 'bin\x64\Cyberpunk2077.exe') 'stub' -NoNewline
New-Item -ItemType Directory -Path $anMod -Force | Out-Null

# Paths in body order, with a shared-prefix run so the block walk has something
# to rebuild - a set of unrelated strings would pass even a broken decoder.
$anPaths = @(
    'base\characters\common\skin\face\microdetail_d.xbm'
    'base\characters\common\skin\face\microdetail_n.xbm'
    'base\gameplay\static_data\database\quest.tweak'
    'base\worlds\03_night_city\sector_a.streamingsector'
    'base\worlds\03_night_city\sector_b.streamingsector'
    'engine\materials\defaults\default.sp'
)
$anIndex = Join-Path $sandbox 'fixture-paths.cwpx'
. $resolver
New-FixtureIndex -Path $anIndex -Paths $anPaths

$vanilla = @($anPaths | ForEach-Object { Get-ResourceHash $_ })
# Hashes of paths no base game ever shipped: the mod-authored side of the
# distinction, and the reason "unresolved" must not be read as "unknown".
$modmade = @(
    Get-ResourceHash 'custom\mymod\jacket.mesh'
    Get-ResourceHash 'custom\mymod\jacket.xbm'
    Get-ResourceHash 'custom\mymod\jacket.app'
)

# top.archive wins everything it shares; bottom.archive ships only files top also
# ships, so nothing of it survives; solo.archive shares nothing with either.
New-FixtureArchive -Path (Join-Path $anMod 'top.archive')    -Hashes ($vanilla[0..3] + $modmade)
New-FixtureArchive -Path (Join-Path $anMod 'bottom.archive') -Hashes ($vanilla[0..1])
New-FixtureArchive -Path (Join-Path $anMod 'solo.archive')   -Hashes ($vanilla[4..5])
Set-Content -LiteralPath (Join-Path $anMod 'modlist.txt') "top.archive`nbottom.archive`nsolo.archive`n" -NoNewline

$anHtml = Join-Path $sandbox 'anatomy.html'
$anMd   = Join-Path $sandbox 'anatomy.md'
$anOut  = Get-AllOutput { & $anatomyTool -GameRoot $anGame -IndexPath $anIndex -Html $anHtml -Md $anMd -SkipRedmod }
$anHtmlText = Get-Content -LiteralPath $anHtml -Raw
$anMdText   = Get-Content -LiteralPath $anMd -Raw

# 4+2+2 vanilla overrides, 3 mod-authored, 11 files, 9 distinct resources.
$anBad = @(
    if ($anOut -notmatch '11 files across 3 archives')  { 'the file total is wrong' }
    if ($anOut -notmatch '8 replace a base-game file')  { 'the override count is wrong - replace/add is the whole report' }
    if ($anOut -notmatch '3 are new')                   { 'mod-authored assets were not counted as new' }
    if ($anOut -notmatch '9 distinct resources')        { 'overlapping claims were not collapsed into one resource' }
)
if ($anBad) { Bad 'anatomy: it tells a replaced file from an added one' ($anBad -join "`n") }
else        { Ok  'anatomy: it tells a replaced file from an added one' }

# The breakdown is what makes the numbers mean anything - it has to name real
# areas and extensions rather than hashes.
$anGroup = @(
    if ($anHtmlText -notmatch 'base\\characters')  { 'the area breakdown does not name base\characters' }
    if ($anHtmlText -notmatch 'base\\worlds')      { 'the area breakdown does not name base\worlds' }
    if ($anHtmlText -notmatch '\.streamingsector') { 'the type breakdown does not name .streamingsector' }
    # Mod-authored paths are unknown by definition, so they must not appear in a
    # breakdown that claims to describe the base game.
    if ($anHtmlText -match 'mymod')                { 'a mod-authored path was counted as a vanilla area' }
)
if ($anGroup) { Bad 'anatomy: the breakdown names real areas and types' ($anGroup -join "`n") }
else          { Ok  'anatomy: the breakdown names real areas and types' }

# bottom.archive ships two files and loses both; solo.archive shares nothing and
# must not be reported as losing anything.
$anLoss = @(
    if ($anOut -notmatch '1 archive\(s\) fully eclipsed') { 'an archive whose every file loses was not reported as eclipsed' }
    if ($anHtmlText -notmatch 'bottom\.archive')          { 'the losing archive is not on the page' }
    if ($anMdText -notmatch 'bottom\.archive')            { 'the losing archive is not in the markdown' }
    if ($anHtmlText -match 'solo\.archive</td><td class="num">[1-9]') { 'an uncontested archive was reported as losing files' }
)
if ($anLoss) { Bad 'anatomy: it names what loses, and only what loses' ($anLoss -join "`n") }
else         { Ok  'anatomy: it names what loses, and only what loses' }

$anMdBad = @(
    if ($anMdText -notmatch '(?m)^# Archive anatomy')   { 'the markdown has no title' }
    if ($anMdText -notmatch '\*\*8\*\* files replace')  { 'the markdown disagrees with the console on the override count' }
    if ($anMdText -notmatch '(?m)^\| Area of the game') { 'the markdown has no area table' }
)
if ($anMdBad) { Bad 'anatomy: the markdown variant carries the same numbers' ($anMdBad -join "`n") }
else          { Ok  'anatomy: the markdown variant carries the same numbers' }

# A mod file sitting at a path the table KNOWS but the game does not ship
# replaces nothing - there is no vanilla file under it. The 2.31 table could
# not say so, and this report counted such files as overrides. Fixture: one
# archive, one shipped path and one known-but-unshipped path.
$cutGame = Join-Path $sandbox 'anatomycut'
$cutMod  = Join-Path $cutGame 'archive\pc\mod'
New-Item -ItemType Directory -Path (Join-Path $cutGame 'bin\x64'), $cutMod -Force | Out-Null
Set-Content -LiteralPath (Join-Path $cutGame 'bin\x64\Cyberpunk2077.exe') 'stub' -NoNewline
$cutPaths = @(
    'base\characters\common\skin\face\microdetail_d.xbm'
    'base\characters\common\skin\face\microdetail_source.glb'
)
$cutIndex = Join-Path $sandbox 'fixture-paths-cut.cwpx'
New-FixtureIndex -Path $cutIndex -Paths $cutPaths -Unshipped @($cutPaths[1])
New-FixtureArchive -Path (Join-Path $cutMod 'cut.archive') -Hashes @($cutPaths | ForEach-Object { Get-ResourceHash $_ })
Set-Content -LiteralPath (Join-Path $cutMod 'modlist.txt') "cut.archive`n" -NoNewline
$cutOut = Get-AllOutput { & $anatomyTool -GameRoot $cutGame -IndexPath $cutIndex -Html (Join-Path $sandbox 'anatomy-cut.html') -SkipRedmod }
$cutBad = @(
    if ($cutOut -notmatch '2 files across 1 archives') { "the file total is wrong:`n$cutOut" }
    if ($cutOut -notmatch '1 replace a base-game file') { 'a file at an unshipped path was counted as replacing vanilla' }
    if ($cutOut -notmatch '1 are new')                  { 'a file at an unshipped path was not counted as new' }
)
if ($cutBad) { Bad 'anatomy: a file at a known-but-unshipped path is an addition' ($cutBad -join "`n") }
else         { Ok  'anatomy: a file at a known-but-unshipped path is an addition' }

# The reader on the same fixtures: three answers from CWPX2, and a CWPX1 file
# (no flag) reads every known path as shipped - what the old table claimed.
. $resolver
$fxBad = @(
    if ((Test-ResourceShipped (Get-ResourceHash $cutPaths[0]) -IndexPath $cutIndex) -ne $true)  { 'CWPX2: a shipped path did not read as shipped' }
    if (($fxGot = Test-ResourceShipped (Get-ResourceHash $cutPaths[1]) -IndexPath $cutIndex) -ne $false) { "CWPX2: an unshipped path did not read as unshipped (got '$fxGot', flags=$($script:CWPX.HasFlags), mask='$script:CwpxUnshipped')" }
    if ((Resolve-ResourceHash (Get-ResourceHash $cutPaths[1]) -IndexPath $cutIndex) -ne $cutPaths[1]) { 'CWPX2: the flag bit corrupted the path lookup' }
    if ($null -ne (Test-ResourceShipped (Get-ResourceHash 'custom\mymod\jacket.mesh') -IndexPath $cutIndex)) { 'CWPX2: an unknown hash got a verdict' }
)
. $resolver
if ((Test-ResourceShipped (Get-ResourceHash $anPaths[0]) -IndexPath $anIndex) -ne $true) { $fxBad += 'CWPX1: a known path did not read as shipped' }
. $resolver
if ($fxBad) { Bad 'resource paths: the reader honours the shipped flag, and CWPX1 still reads' ($fxBad -join "`n") }
else        { Ok  'resource paths: the reader honours the shipped flag, and CWPX1 still reads' }

# ============================================================ upstream guard =
#
# The guard has to be right about FOUR states and it has to be quiet in the
# fifth, and every one of them is easy to get subtly wrong in a way that looks
# like it works:
#
#   a clean tree                 -> silence. A guard that talks on a clean tree
#                                   gets switched off within a week.
#   modified AND registered      -> a known local customization, NOT a finding.
#                                   Getting this wrong is what makes people who
#                                   legitimately customise their copy disable it.
#   modified and NOT registered  -> the finding. This is the whole point.
#   a missing manifest           -> say so. Deleting the manifest is the cheapest
#                                   way to make every other difference invisible,
#                                   so silence here would be the worst answer.
#
# Everything runs against a synthetic family in the sandbox, with an explicit
# -Root and -RecordsRoot, so nothing here reads or writes the real repo, the
# real records folder, or the real manifest.

. (Join-Path $Root 'skills\cyberwise\tools\UpstreamGuard.ps1')

function New-FixtureFamily {
    param([string]$Name)
    $f = Join-Path $sandbox $Name
    foreach ($d in 'skills\cyberwise\tools', 'skills\cyberwise-demo\tools', 'tests') {
        New-Item -ItemType Directory -Path (Join-Path $f $d) -Force | Out-Null
    }
    Set-Content -LiteralPath (Join-Path $f 'install.ps1') "# install.ps1 -- fixture.`n" -NoNewline
    Set-Content -LiteralPath (Join-Path $f 'tests\Test-Fixture.ps1') "# Test-Fixture.ps1 -- fixture.`n" -NoNewline
    Set-Content -LiteralPath (Join-Path $f 'skills\cyberwise\SKILL.md') "# fixture front door`n" -NoNewline
    Set-Content -LiteralPath (Join-Path $f 'skills\cyberwise-demo\SKILL.md') "# fixture topic skill`n" -NoNewline
    Set-Content -LiteralPath (Join-Path $f 'skills\cyberwise\tools\Alpha.ps1') "# Alpha.ps1 -- fixture tool.`nWrite-Host 'alpha'`n" -NoNewline
    Set-Content -LiteralPath (Join-Path $f 'skills\cyberwise-demo\tools\Beta.ps1') "# Beta.ps1 -- fixture tool.`nWrite-Host 'beta'`n" -NoNewline
    return $f
}

$ugRoot    = New-FixtureFamily -Name 'guard-family'
$ugRecords = Join-Path $sandbox 'guard-records'
$ugAlpha   = Join-Path $ugRoot 'skills\cyberwise\tools\Alpha.ps1'
$ugBeta    = Join-Path $ugRoot 'skills\cyberwise-demo\tools\Beta.ps1'

Write-CwManifest -Root $ugRoot | Out-Null

function Get-UgState {
    param([string]$Rel)
    $res = Test-CwUpstream -Root $ugRoot -RecordsRoot $ugRecords
    $hit = @($res.Findings | Where-Object { $_.Path -eq $Rel })
    if (-not $hit.Count) { return $null }
    return $hit[0]
}

# --- 1. a clean tree ---------------------------------------------------------

$ugClean = Test-CwUpstream -Root $ugRoot -RecordsRoot $ugRecords
$ugCleanBad = @(
    if (-not $ugClean.Ok)          { 'a freshly generated manifest did not agree with the files it was generated from' }
    if ($ugClean.Checked -ne 6)    { "checked $($ugClean.Checked) files, expected 6 (2 SKILL.md, 2 tools, 1 test, install.ps1)" }
    if ($ugClean.Unregistered)     { "$($ugClean.Unregistered) unregistered on a clean tree" }
    if ($ugClean.Missing)          { "$($ugClean.Missing) missing on a clean tree" }
    if ($ugClean.New)              { "$($ugClean.New) new on a clean tree" }
)
if ($ugCleanBad) { Bad 'upstream: a clean tree reports nothing' ($ugCleanBad -join "`n") }
else             { Ok  'upstream: a clean tree reports nothing' }

# The startup advisory is the thing that actually fires, on every tool run, and
# it has to be SILENT here. One stray line and it gets removed from the tools.
$env:CYBERWISE_NO_GUARD = ''
Remove-Variable -Name CwStartupGuardRan -Scope Global -ErrorAction SilentlyContinue
$ugQuiet = Get-AllOutput { Invoke-CwStartupGuard -Root $ugRoot -RecordsRoot $ugRecords }
if ($ugQuiet.Trim()) { Bad 'upstream: the startup guard is silent on a clean tree' "it printed:`n$ugQuiet" }
else                 { Ok  'upstream: the startup guard is silent on a clean tree' }

# --- 2. modified and NOT registered -----------------------------------------

Add-Content -LiteralPath $ugAlpha -Value "Write-Host 'an edit nobody wrote down'`n" -NoNewline

$ugUnreg = Get-UgState 'skills/cyberwise/tools/Alpha.ps1'
$ugUnregBad = @(
    if (-not $ugUnreg)                        { 'a modified file was not reported at all' }
    elseif ($ugUnreg.State -ne 'UNREGISTERED'){ "reported $($ugUnreg.State), expected UNREGISTERED" }
    # THE TONE IS PART OF THE DESIGN. Plenty of people legitimately want their
    # copy changed; a check that calls them a criminal for it gets disabled, and
    # then it protects nobody. It reports a difference, never an accusation.
    elseif ($ugUnreg.Detail -match '(?i)corrupt|tamper|malicious|attack') {
        "the wording accuses rather than reports: $($ugUnreg.Detail)"
    }
)
if ($ugUnregBad) { Bad 'upstream: an unregistered modification is the finding' ($ugUnregBad -join "`n") }
else             { Ok  'upstream: an unregistered modification is the finding' }

Remove-Variable -Name CwStartupGuardRan -Scope Global -ErrorAction SilentlyContinue
$ugLoud = Get-AllOutput { Invoke-CwStartupGuard -Root $ugRoot -RecordsRoot $ugRecords }
# Count the MESSAGES, not the rendered lines. Out-String wraps at the console
# width, so a single Write-Host arrives as two lines in a narrow terminal and an
# assertion on line count fails for the width of the window it ran in.
$ugLoudBad = @(
    if (-not $ugLoud.Trim())                    { 'the startup guard said nothing about an unregistered change' }
    $n = ([regex]::Matches($ugLoud, 'cyberwise:')).Count
    if ($n -gt 1)                               { "the startup guard emitted $n messages; it must be one" }
    if ($ugLoud.Trim().Length -gt 220)          { "the advisory is $($ugLoud.Trim().Length) chars - it has stopped being one short line" }
    if ($ugLoud -notmatch 'Test-Upstream\.ps1') { 'the advisory does not say where to look for the detail' }
    if ($ugLoud -match '(?i)corrupt|tamper|malicious') { 'the advisory accuses rather than reports' }
)
if ($ugLoudBad) { Bad 'upstream: the startup guard says exactly one line when it is not clean' ($ugLoudBad -join "`n") }
else            { Ok  'upstream: the startup guard says exactly one line when it is not clean' }

# --- 3. modified AND registered ----------------------------------------------

Register-CwChange -Root $ugRoot -RecordsRoot $ugRecords `
    -File 'skills/cyberwise/tools/Alpha.ps1' `
    -What 'added a line' -Why 'the fixture needed one' -ApprovedBy 'the test suite' *>$null

$ugReg = Get-UgState 'skills/cyberwise/tools/Alpha.ps1'
$ugRegBad = @(
    if (-not $ugReg)                       { 'the registered file vanished from the report' }
    elseif ($ugReg.State -ne 'REGISTERED') { "reported $($ugReg.State), expected REGISTERED" }
)
$ugAfter = Test-CwUpstream -Root $ugRoot -RecordsRoot $ugRecords
$ugRegBad += @(
    # A registered change must not count as a finding. This is the assertion that
    # keeps the check usable by anybody who has customised their copy on purpose.
    if (-not $ugAfter.Ok)        { 'a registered customization still counted as a finding' }
    if ($ugAfter.Registered -ne 1) { "reported $($ugAfter.Registered) registered, expected 1" }
)
if ($ugRegBad) { Bad 'upstream: a registered modification is a known customization, not a finding' ($ugRegBad -join "`n") }
else           { Ok  'upstream: a registered modification is a known customization, not a finding' }

Remove-Variable -Name CwStartupGuardRan -Scope Global -ErrorAction SilentlyContinue
$ugRegQuiet = Get-AllOutput { Invoke-CwStartupGuard -Root $ugRoot -RecordsRoot $ugRecords }
if ($ugRegQuiet.Trim()) { Bad 'upstream: the startup guard is silent once a change is registered' "it printed:`n$ugRegQuiet" }
else                    { Ok  'upstream: the startup guard is silent once a change is registered' }

# The register has two readers and both have to work: a person a year later, and
# the update flow that re-applies customizations after pulling upstream. So the
# entry has to carry the prose AND the fields, and a copy of the file to
# re-derive from.
$ugEntries = (Get-CwChangeRegister -RecordsRoot $ugRecords).Entries
$ugE = @($ugEntries | Where-Object { $_.File -eq 'skills/cyberwise/tools/Alpha.ps1' -and $_.Status -eq 'active' })
$ugFmtBad = @(
    if ($ugE.Count -ne 1)                      { "found $($ugE.Count) active entries for Alpha.ps1, expected 1" }
    else {
        $e = $ugE[0]
        if ($e.What -notmatch 'added a line')       { 'the entry lost what changed' }
        if ($e.Why  -notmatch 'fixture needed one') { 'the entry lost why' }
        if ($e.ApprovedBy -ne 'the test suite')     { 'the entry lost who approved it' }
        if (-not $e.Recorded)                       { 'the entry has no timestamp' }
        # An explicit UTC offset, not a bare local time. Half the crash reasoning
        # in this family once went wrong on exactly that.
        if ($e.Recorded -notmatch '[+-]\d{2}:\d{2}$') { "the timestamp carries no UTC offset: $($e.Recorded)" }
        if (-not $e.Upstream)                       { 'the entry does not say which upstream version it was made against' }
        if (-not $e.Copy)                           { 'the entry points at no copy of the modified file' }
        else {
            $cp = Join-Path $ugRecords $e.Copy
            if (-not (Test-Path -LiteralPath $cp))  { "the copy the entry names is not there: $cp" }
            elseif ((Get-CwContentHash -Path $cp).Sha -ne $e.Sha) { 'the stored copy is not the file that was registered' }
        }
    }
)
if ($ugFmtBad) { Bad 'upstream: a register entry carries what, why, who, and a copy to re-derive from' ($ugFmtBad -join "`n") }
else           { Ok  'upstream: a register entry carries what, why, who, and a copy to re-derive from' }

# --- 3b. registered, then changed AGAIN --------------------------------------
#
# The subtle one. An entry that no longer describes the file is not a record of
# the file - it is a record of something the file used to be. Treating it as
# cover would mean one registration blesses every later edit to that path, which
# is exactly the hole somebody would use.

Add-Content -LiteralPath $ugAlpha -Value "Write-Host 'and another, after registering'`n" -NoNewline
$ugStale = Get-UgState 'skills/cyberwise/tools/Alpha.ps1'
$ugStaleBad = @(
    if (-not $ugStale)                         { 'the file vanished from the report' }
    elseif ($ugStale.State -ne 'UNREGISTERED') { "reported $($ugStale.State) - a stale entry was treated as cover for a later edit" }
    elseif ($ugStale.Detail -notmatch '(?i)again') { 'the report does not say the entry is now out of date' }
)
if ($ugStaleBad) { Bad 'upstream: an entry that no longer matches the file stops covering it' ($ugStaleBad -join "`n") }
else             { Ok  'upstream: an entry that no longer matches the file stops covering it' }

# --- 4. missing, and new -----------------------------------------------------
#
# Reported DISTINCTLY. "Something is different" is not actionable; a file that is
# gone and a file that has appeared need opposite responses.

Remove-Item -LiteralPath $ugBeta -Force
$ugNewTool = Join-Path $ugRoot 'skills\cyberwise-demo\tools\Gamma.ps1'
Set-Content -LiteralPath $ugNewTool -Value "# Gamma.ps1 -- arrived from nowhere.`n" -NoNewline

$ugMix = Test-CwUpstream -Root $ugRoot -RecordsRoot $ugRecords
$ugMixBad = @(
    if ($ugMix.Missing -ne 1) { "reported $($ugMix.Missing) missing, expected 1 (Beta.ps1)" }
    if ($ugMix.New -ne 1)     { "reported $($ugMix.New) new, expected 1 (Gamma.ps1)" }
    if (@($ugMix.Findings | Where-Object { $_.State -eq 'MISSING' -and $_.Path -eq 'skills/cyberwise-demo/tools/Beta.ps1' }).Count -ne 1) {
        'the deleted file was not reported as MISSING by name'
    }
    if (@($ugMix.Findings | Where-Object { $_.State -eq 'NEW' -and $_.Path -eq 'skills/cyberwise-demo/tools/Gamma.ps1' }).Count -ne 1) {
        'the added file was not reported as NEW by name'
    }
)
if ($ugMixBad) { Bad 'upstream: a missing file and a new one are reported distinctly' ($ugMixBad -join "`n") }
else           { Ok  'upstream: a missing file and a new one are reported distinctly' }

# --- 5. no manifest ----------------------------------------------------------

$ugManifest = Get-CwManifestPath -Root $ugRoot
Remove-Item -LiteralPath $ugManifest -Force
$ugNone = Test-CwUpstream -Root $ugRoot -RecordsRoot $ugRecords
$ugNoneBad = @(
    if ($ugNone.Reason -ne 'nomanifest') { "reported '$($ugNone.Reason)', expected 'nomanifest'" }
    if ($ugNone.Ok)                      { 'a missing manifest reported as OK - every difference would be invisible' }
)
Remove-Variable -Name CwStartupGuardRan -Scope Global -ErrorAction SilentlyContinue
$ugNoneOut = Get-AllOutput { Invoke-CwStartupGuard -Root $ugRoot -RecordsRoot $ugRecords }
$ugNoneBad += @(
    # Silence here would make deleting one file the way to switch the whole guard
    # off, which is precisely the move worth noticing.
    if (-not $ugNoneOut.Trim())                     { 'the startup guard said nothing about a missing manifest' }
    if ($ugNoneOut -notmatch 'New-UpstreamManifest') { 'it does not say how to rebuild the manifest' }
)
if ($ugNoneBad) { Bad 'upstream: a missing manifest is reported, not silently passed' ($ugNoneBad -join "`n") }
else            { Ok  'upstream: a missing manifest is reported, not silently passed' }

# --- 6. the generator is separate from the check -----------------------------
#
# If checking could also regenerate, the first thing anybody would do on seeing a
# finding is run the fix, and the guard would bless whatever it found. The two
# actions live in two files for that reason, and neither of them may grow the
# other's behaviour.

$ugCheckTool = Join-Path $Root 'skills\cyberwise\tools\Test-Upstream.ps1'
$ugCheckText = Get-Content -LiteralPath $ugCheckTool -Raw
$ugSepBad = @(
    if ($ugCheckText -match '(?m)^\s*\[switch\]\s*\$(Fix|Write|Regenerate|Update|Bless)\b') {
        'the checker has grown a switch that rewrites the manifest'
    }
    if ($ugCheckText -match 'Write-CwManifest') { 'the checker calls Write-CwManifest' }
)
# And the generator must not write by default, or "let me just look" writes.
$ugGenText = Get-Content -LiteralPath (Join-Path $Root 'skills\cyberwise\tools\New-UpstreamManifest.ps1') -Raw
$ugSepBad += @(
    if ($ugGenText -notmatch '(?m)^\s*\[switch\]\s*\$Write\b') { 'the generator has no -Write switch, so it must write by default' }
)
$ugFresh = New-FixtureFamily -Name 'guard-noauto'
& (Join-Path $Root 'skills\cyberwise\tools\New-UpstreamManifest.ps1') -Root $ugFresh *>$null
$ugSepBad += @(
    if (Test-Path -LiteralPath (Get-CwManifestPath -Root $ugFresh)) {
        'running the generator with no -Write created a manifest anyway'
    }
)
if ($ugSepBad) { Bad 'upstream: blessing a change is a separate, deliberate action' ($ugSepBad -join "`n") }
else           { Ok  'upstream: blessing a change is a separate, deliberate action' }

# --- 7. the guard never blocks anything --------------------------------------
#
# It is advisory BY DESIGN and it is deliberately not a PreToolUse hook: one of
# those fails closed and blocks every Edit in every session on the machine,
# including the edit that would fix it. That has bitten this setup before. So a
# guard that is broken, or looking at a tree it cannot make sense of, must cost a
# line of output and nothing else.

Remove-Variable -Name CwStartupGuardRan -Scope Global -ErrorAction SilentlyContinue
$ugBrokenRoot = Join-Path $sandbox 'guard-nothing-here'
New-Item -ItemType Directory -Path $ugBrokenRoot -Force | Out-Null
$global:LASTEXITCODE = 0
$ugSafe = Get-AllOutput { Invoke-CwStartupGuard -Root $ugBrokenRoot -RecordsRoot $ugRecords }
$ugSafeBad = @(
    if ($ugSafe -match 'Exception|at <ScriptBlock>') { "the guard threw instead of staying quiet:`n$ugSafe" }
    if ($LASTEXITCODE -ne 0)                         { "the guard set an exit code ($LASTEXITCODE)" }
)
if ($ugSafeBad) { Bad 'upstream: a guard with nothing to check costs a line, not a failure' ($ugSafeBad -join "`n") }
else            { Ok  'upstream: a guard with nothing to check costs a line, not a failure' }

$env:CYBERWISE_NO_GUARD = '1'

# --- 8. it does not slow a tool down -----------------------------------------
#
# A guard that makes every tool feel sluggish gets ripped out, and then none of
# the above matters. Two cold processes each way; the guard has to stay a small
# fraction of what the interpreter costs to start at all.
if ($Quick) {
    Skip 'upstream: the startup guard does not noticeably slow a tool' 'timing needs cold processes; -Quick is for the mutation harness'
} else {
    $ugTimeTool = Join-Path $Root 'skills\cyberwise\tools\Get-ToolIndex.ps1'
    function Measure-Cold {
        param([string]$NoGuard)
        $best = [double]::MaxValue
        1..2 | ForEach-Object {
            $ms = (Measure-Command {
                pwsh -NoProfile -NonInteractive -Command "`$env:CYBERWISE_NO_GUARD='$NoGuard'; & '$ugTimeTool' -Root '$Root' -Check" *>$null
            }).TotalMilliseconds
            if ($ms -lt $best) { $best = $ms }
        }
        return $best
    }
    $ugOn  = Measure-Cold -NoGuard ''
    $ugOff = Measure-Cold -NoGuard '1'
    $ugCost = [int]($ugOn - $ugOff)
    # 250 ms is the ceiling, not the target - it measures at about a third of
    # that. A real regression here is an accidental O(files x files) or a reach
    # for Get-ChildItem, and either blows straight past this.
    if ($ugCost -gt 250) {
        Bad 'upstream: the startup guard does not noticeably slow a tool' "the guard added ${ugCost} ms to a tool run ($([int]$ugOff) ms -> $([int]$ugOn) ms)"
    } else {
        Ok "upstream: the startup guard does not noticeably slow a tool (+${ugCost} ms on a $([int]$ugOff) ms run)"
    }
}

# ============================================================ crash watch ==
#
# -Status has to describe THREE autostart routes: a scheduled task, this
# script's own Run entry, and the TRAY's, which starts the watcher itself under
# a different value name. Knowing only its own two, it printed "not registered"
# and "process running" together on a working tray install - which reads as
# "somebody started this by hand and it is gone after a reboot", the opposite of
# what was true.
#
# PARTIAL BY DESIGN: the registered branches need real HKCU\...\Run values, and
# writing autostart entries on the machine running the tests is not worth the
# residue if a run is interrupted. What is pinned here is the branch that was
# restructured - none of the three present - plus the invariant that -Status
# never claims a route it has not found.
$rcw = Join-Path $Root 'skills\cyberwise-crashes\tools\Register-CrashWatch.ps1'
if (-not (Test-Path -LiteralPath $rcw)) {
    Skip 'crash watch: -Status names only the autostart route it actually found' 'Register-CrashWatch.ps1 is not present'
} else {
    $absent = 'Cyberwise test value that does not exist ' + [guid]::NewGuid().ToString('N')
    $stat = Get-AllOutput {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $rcw -Status `
            -RunValueName $absent -TrayRunValueName $absent -TaskName $absent
    }
    $rcwBad = @(
        if ($LASTEXITCODE -ne 0)          { "-Status exited $LASTEXITCODE with nothing wrong" }
        if ($stat -notmatch 'not registered') { '-Status did not say the watcher is unregistered when no route exists' }
        # It must still answer the other half of the question. "Not registered"
        # and "not running" are different facts and the user needs both.
        if ($stat -notmatch 'process')    { '-Status reported registration but never mentioned the process' }
        # The failure this guards: claiming a route that was not found.
        if ($stat -match 'started at logon by the Cyberwise tray') { '-Status claimed the tray route with no tray Run entry present' }
        if ($stat -match 'registered as a logon Run entry')        { '-Status claimed its own Run entry with none present' }
    )
    if ($rcwBad) { Bad 'crash watch: -Status names only the autostart route it actually found' ($rcwBad -join "`n") }
    else         { Ok  'crash watch: -Status names only the autostart route it actually found' }
}

# ================================================================ endpoint ==
#
# The endpoint is the only thing in this family that listens on a socket and can
# start a process, so its gate is the one piece of code here where being wrong
# is a security problem rather than a wrong answer. It is driven over real HTTP
# against a real listener on purpose: the gate lives in the request loop, and a
# test that re-implemented the decision would agree with itself while the
# shipped loop did something else.

$epTool = Join-Path $Root 'skills\cyberwise\tools\Start-CwEndpoint.ps1'
if (-not (Test-Path -LiteralPath $epTool)) {
    Skip 'endpoint: the loopback gate refuses everything it should' 'Start-CwEndpoint.ps1 is not present'
} else {
    $epRoot = Join-Path $sandbox 'endpoint'
    New-Item -ItemType Directory -Path $epRoot -Force | Out-Null

    # Two actions: one this mode may run, one it may not. Both point at a
    # READ-ONLY tool, so a gate that wrongly opens cannot damage the fixture -
    # the test would fail, which is the point, without side effects.
    $epActions = @'
{
  "actions": [
    { "id": "readonly", "title": "Read-only check", "requires": "tool",
      "summary": "Runs a read-only report.", "cooldownSec": 1,
      "prompt": "PROMPT-FOR-READONLY",
      "run": { "skill": "cyberwise", "script": "Test-Upstream.ps1", "args": [] } },
    { "id": "agentonly", "title": "Agent-only thing", "requires": "agent",
      "summary": "Must be refused below agent mode.",
      "prompt": "PROMPT-FOR-AGENTONLY",
      "run": { "skill": "cyberwise", "script": "Test-Upstream.ps1", "args": [] } }
  ]
}
'@
    $epActionsFile = Join-Path $epRoot 'actions.json'
    Set-Content -LiteralPath $epActionsFile -Value $epActions

    function Get-FreeLoopbackPort {
        $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop(); $p
    }

    function Start-Endpoint {
        param([string] $Mode)
        $port = Get-FreeLoopbackPort
        $proc = Start-Process -FilePath 'powershell.exe' -PassThru -WindowStyle Hidden -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $epTool,
            '-Port', $port, '-Mode', $Mode, '-Records', $epRoot, '-ActionsFile', $epActionsFile)
        $u = "http://127.0.0.1:$port"
        foreach ($i in 1..60) {
            try {
                $r = Invoke-WebRequest -Uri "$u/health" -TimeoutSec 2 -SkipHttpErrorCheck -ErrorAction Stop
                if ($r.StatusCode -eq 200) { return [pscustomobject]@{ Url = $u; Proc = $proc; Port = $port } }
            } catch { }
            Start-Sleep -Milliseconds 150
        }
        try { $proc | Stop-Process -Force -ErrorAction SilentlyContinue } catch { }
        return $null
    }

    function Invoke-Ep {
        param([string]$Url, [string]$Path, [string]$Method = 'GET',
              [string]$Token, [string]$Origin, [string]$Body)
        $h = @{}
        if ($Token)  { $h['X-Cyberwise-Token'] = $Token }
        if ($Origin) { $h['Origin'] = $Origin }
        $p = @{ Uri = "$Url$Path"; Method = $Method; Headers = $h
                TimeoutSec = 20; SkipHttpErrorCheck = $true; ErrorAction = 'Stop' }
        if ($Body) { $p.Body = $Body; $p.ContentType = 'application/json' }
        Invoke-WebRequest @p
    }

    $ep = Start-Endpoint -Mode 'tool'
    if (-not $ep) {
        Skip 'endpoint: the loopback gate refuses everything it should' 'the listener did not come up on a free loopback port'
    } else {
        try {
            $tok = (Get-Content -LiteralPath (Join-Path $epRoot 'endpoint.token') -Raw).Trim()
            $u   = $ep.Url
            $bad = @()

            # --- the token ---
            if ((Invoke-Ep $u '/actions').StatusCode -ne 401)                        { $bad += '/actions served without a token' }
            if ((Invoke-Ep $u '/actions' -Token 'deadbeef').StatusCode -ne 401)      { $bad += '/actions served to a wrong token' }
            if ((Invoke-Ep $u '/actions' -Token $tok).StatusCode -ne 200)            { $bad += '/actions refused the real token' }
            # /health must NOT need one, or a page cannot detect the service to
            # degrade away from it - which is the whole reason it degrades.
            if ((Invoke-Ep $u '/health').StatusCode -ne 200)                         { $bad += '/health required a token, so a page cannot detect the service' }

            # --- the origin, which is the check that actually stops a website ---
            # A page on the open internet can make a browser POST here. It cannot
            # forge Origin. Every route must refuse a real one, INCLUDING with a
            # valid token, or the token becomes the only thing standing there.
            foreach ($route in '/health', '/actions') {
                if ((Invoke-Ep $u $route -Origin 'https://evil.example' -Token $tok).StatusCode -ne 403) {
                    $bad += "$route served a web origin"
                }
            }
            if ((Invoke-Ep $u '/invoke' -Method POST -Origin 'https://evil.example' -Token $tok -Body '{"id":"readonly"}').StatusCode -ne 403) {
                $bad += '/invoke ran for a web origin holding a valid token'
            }
            # The preflight is where a browser asks BEFORE sending the real
            # request, so refusing it there is what makes the custom header safe.
            if ((Invoke-Ep $u '/health' -Method OPTIONS -Origin 'https://evil.example').StatusCode -ne 403) {
                $bad += 'a web origin was granted a CORS preflight'
            }
            if ((Invoke-Ep $u '/health' -Method OPTIONS -Origin 'null').StatusCode -ne 204) {
                $bad += 'a file:// page was refused its CORS preflight'
            }
            # Never '*': that hands the response to every site on the internet.
            $pf = Invoke-Ep $u '/health' -Method OPTIONS -Origin 'null'
            if ($pf.Headers['Access-Control-Allow-Origin'] -contains '*') {
                $bad += 'the endpoint answers with a wildcard allow-origin'
            }

            # --- the request names an ID and nothing else ---
            if ((Invoke-Ep $u '/invoke' -Method POST -Token $tok -Body '{"id":"../../evil"}').StatusCode -ne 404) {
                $bad += 'an unknown action id was not refused'
            }
            if ((Invoke-Ep $u '/nope' -Token $tok).StatusCode -ne 404) { $bad += 'an unknown route was not refused' }

            # --- the mode gate ---
            $r = (Invoke-Ep $u '/invoke' -Method POST -Token $tok -Body '{"id":"agentonly"}').Content | ConvertFrom-Json
            if ($r.ran)             { $bad += 'an agent-only action ran while the endpoint was in tool mode' }
            if ($r.reason -ne 'mode') { $bad += "an agent-only action was refused for '$($r.reason)', not the mode" }

            # --- and a permitted action really does run ---
            $r = (Invoke-Ep $u '/invoke' -Method POST -Token $tok -Body '{"id":"readonly"}').Content | ConvertFrom-Json
            if (-not $r.ran) { $bad += "a permitted action did not run: $($r.error)" }

            # --- /actions carries the REAL prompt, because the ? lightbox reads
            # it from here. A page shipping its own copy could show one thing and
            # send another, which would make inspecting it theatre.
            $list = (Invoke-Ep $u '/actions' -Token $tok).Content | ConvertFrom-Json
            $ro = $list.actions | Where-Object id -eq 'readonly'
            $ao = $list.actions | Where-Object id -eq 'agentonly'
            if ($ro.prompt -ne 'PROMPT-FOR-READONLY')  { $bad += '/actions did not return the action prompt the lightbox shows' }
            if (-not $ro.permitted) { $bad += 'a tool action was marked not permitted in tool mode' }
            if ($ao.permitted)      { $bad += 'an agent action was marked permitted in tool mode' }

            if ($bad) { Bad 'endpoint: the loopback gate refuses everything it should' ($bad -join "`n") }
            else      { Ok  'endpoint: the loopback gate refuses everything it should' }
        } finally {
            try { $ep.Proc | Stop-Process -Force -ErrorAction SilentlyContinue } catch { }
        }
    }

    # PROMPT MODE EXECUTES NOTHING. This is the default, and it is what the user
    # chose when they wanted the button to hand them a prompt rather than act.
    # If it ever runs anything, the setting is decoration.
    $ep2 = Start-Endpoint -Mode 'prompt'
    if (-not $ep2) {
        Skip 'endpoint: prompt mode hands back text and runs nothing' 'the listener did not come up'
    } else {
        try {
            $tok = (Get-Content -LiteralPath (Join-Path $epRoot 'endpoint.token') -Raw).Trim()
            $bad = @()
            $r = (Invoke-Ep $ep2.Url '/invoke' -Method POST -Token $tok -Body '{"id":"readonly"}').Content | ConvertFrom-Json
            if ($r.ran)                                 { $bad += 'prompt mode executed an action' }
            if ($r.prompt -ne 'PROMPT-FOR-READONLY')    { $bad += 'prompt mode did not hand back the action prompt' }
            $list = (Invoke-Ep $ep2.Url '/actions' -Token $tok).Content | ConvertFrom-Json
            if (@($list.actions | Where-Object permitted).Count) { $bad += 'an action was marked permitted in prompt mode' }
            if ($bad) { Bad 'endpoint: prompt mode hands back text and runs nothing' ($bad -join "`n") }
            else      { Ok  'endpoint: prompt mode hands back text and runs nothing' }
        } finally {
            try { $ep2.Proc | Stop-Process -Force -ErrorAction SilentlyContinue } catch { }
        }
    }

    # Every decision is written down, refusals included - the log is the only
    # record that anything asked at all.
    $epLog = Join-Path $epRoot 'endpoint.log'
    if (-not (Test-Path -LiteralPath $epLog)) {
        Bad 'endpoint: every refusal is written to the audit log' 'no log was written at all'
    } else {
        $lg = Get-Content -LiteralPath $epLog -Raw
        $lbad = @()
        if ($lg -notmatch 'refused\s+origin=https://evil\.example') { $lbad += 'a refused web origin left no audit line' }
        if ($lg -notmatch 'refused\s+bad or missing token')         { $lbad += 'a refused token left no audit line' }
        if ($lg -notmatch "refused\s+unknown action")               { $lbad += 'an unknown action left no audit line' }
        if ($lg -notmatch 'run\s+readonly')                         { $lbad += 'an action that ran left no audit line' }
        if ($lbad) { Bad 'endpoint: every refusal is written to the audit log' ($lbad -join "`n") }
        else       { Ok  'endpoint: every refusal is written to the audit log' }
    }
}

# =================================================================== report ==

Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue

# --- the crash-dump catcher, proven against a real fault ----------------------
# A capture path that has never been shown to catch anything is a capture path
# nobody should trust - and on 2026-09-10 that bill came due. The catcher armed
# only a FIRST-chance handler, the game faulted while cdb was still attaching,
# and the fault came back as second chance with the handler never firing: 15 MB
# of log, no stack, no !analyze, no minidump.
#
# So this compiles a program that faults ON PURPOSE and asserts the whole path
# end to end. It is slower than the rest of the suite and worth every second.

# Ask the TOOL where cdb is, never a second list kept here. A copy drifted:
# this list had the SDK path and the tool did not, so on a runner with only the
# SDK the test went ahead, the tool threw "cdb.exe not found", and the throw
# took the whole suite down - every release run from 2026-09-17 to 2026-12-20.
$cdbStatus = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'skills\cyberwise-crashes\tools\Watch-CrashDump.ps1') -Status -ProcessName 'cw-no-such-process' -Dir (Join-Path $sandbox 'cdbstatus') 2>&1 | Out-String
$cdbExe = if ($cdbStatus -match '(?m)^cdb\s+(?!NOT FOUND)(\S.*?)\s*$') { $Matches[1] } else { $null }

$cscExe = @(
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe')
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $cdbExe) {
    Skip 'catcher: an access violation is captured with a stack and a minidump' 'cdb not installed (winget install Microsoft.WinDbg)'
} elseif (-not $cscExe) {
    Skip 'catcher: an access violation is captured with a stack and a minidump' 'no csc.exe to build the faulting helper'
} else {
    $cdDir = Join-Path $sandbox 'catcher'
    New-Item -ItemType Directory -Path $cdDir -Force | Out-Null
    $faultSrc = Join-Path $cdDir 'fault.cs'
    # The sleep is the point: the debugger must be attached and armed BEFORE the
    # fault, which is the ordering the tool gets wrong when it is wrong.
    @'
using System;
using System.Runtime.InteropServices;
using System.Threading;
class F { static int Main() { Thread.Sleep(6000); Marshal.ReadInt32(new IntPtr(0x10)); return 0; } }
'@ | Set-Content -LiteralPath $faultSrc -Encoding UTF8

    $faultExe = Join-Path $cdDir 'cwfault.exe'
    & $cscExe /nologo /target:exe /platform:x64 "/out:$faultExe" $faultSrc 2>&1 | Out-Null

    if (-not (Test-Path $faultExe)) {
        Skip 'catcher: an access violation is captured with a stack and a minidump' 'faulting helper did not build'
    } else {
        $fp = Start-Process -FilePath $faultExe -PassThru
        Start-Sleep -Seconds 1
        # A throw from the tool must fail THIS test, not end the suite.
        try {
            & (Join-Path $Root 'skills\cyberwise-crashes\tools\Watch-CrashDump.ps1') `
                -ProcessName 'cwfault' -AttachNow -Dir $cdDir -WaitMinutes 1 2>&1 | Out-Null
        } catch { Write-Host "  catcher threw: $($_.Exception.Message)" }
        try { if (-not $fp.HasExited) { $fp.Kill() } } catch { }

        $cdLog  = Get-ChildItem $cdDir -Filter 'cdb-*.log' -ErrorAction SilentlyContinue |
                    Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $cdDump = @(Get-ChildItem $cdDir -Filter '*.dmp' -ErrorAction SilentlyContinue)
        $cdTxt  = if ($cdLog) { Get-Content -LiteralPath $cdLog.FullName -Raw } else { '' }

        if ($cdTxt -match '==CW_AV==' -and $cdDump.Count -ge 1) {
            Ok 'catcher: an access violation is captured with a stack and a minidump'
        } else {
            Bad 'catcher: an access violation is captured with a stack and a minidump' `
                "marker=$($cdTxt -match '==CW_AV==') dumps=$($cdDump.Count)"
        }

        # The regression that produced all this: first-chance-only arming.
        if ($cdTxt -match '-c2 "') {
            Ok 'catcher: a second-chance handler is armed, not first chance alone'
        } else {
            Bad 'catcher: a second-chance handler is armed, not first chance alone' 'no -c2 in the arming command'
        }

        # And the block that survives a fault already in flight at attach time.
        if ($cdTxt -match '==CW== attach context' -and $cdTxt -match 'Last event:') {
            Ok 'catcher: the state at attach is recorded before arming'
        } else {
            Bad 'catcher: the state at attach is recorded before arming' 'no attach-context capture in the log'
        }

        # -Loop MUST SURVIVE A SESSION ENDING. It did not, for its whole life.
        #
        # `-Loop` printed "waiting for the next launch" and then the process
        # terminated - so it never armed for a second session, and the message
        # was false rather than merely useless. That one defect is behind most
        # of the missing stacks on the reference install: the catcher was armed
        # by hand, caught at most one session, died silently, and had to be
        # started again by somebody who noticed.
        #
        # Three sessions from ONE arming is the contract. Two would pass by
        # accident if the loop ran exactly once more.
        $loopDir = Join-Path $sandbox 'catcherloop'
        New-Item -ItemType Directory -Path $loopDir -Force | Out-Null
        $loopSrc = Join-Path $loopDir 'g.cs'
        'class P { static int Main(){ System.Threading.Thread.Sleep(4000); return 0; } }' |
            Set-Content -LiteralPath $loopSrc -Encoding UTF8
        $loopExe = Join-Path $loopDir 'cwloopgame.exe'
        & $cscExe '/nologo' '/target:exe' '/platform:x64' "/out:$loopExe" $loopSrc 2>&1 | Out-Null

        if (-not (Test-Path $loopExe)) {
            Skip 'catcher: one arming covers every later session, not just the first' 'stand-in did not build'
        } else {
            $loopHost = Start-Process powershell.exe -PassThru -WindowStyle Hidden `
                -RedirectStandardOutput (Join-Path $loopDir 'out.txt') `
                -RedirectStandardError  (Join-Path $loopDir 'err.txt') `
                -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',
                    (Join-Path $Root 'skills\cyberwise-crashes\tools\Watch-CrashDump.ps1'),
                    '-ProcessName','cwloopgame','-Dir',$loopDir,'-Loop','-AttachNow')
            Start-Sleep -Seconds 4
            foreach ($round in 1..3) {
                Start-Process $loopExe -WindowStyle Hidden | Out-Null
                Start-Sleep -Seconds 11
            }
            Start-Sleep -Seconds 3
            $loopLogs  = @(Get-ChildItem $loopDir -Filter 'cdb-*.log' -ErrorAction SilentlyContinue)
            $loopAlive = -not $loopHost.HasExited
            try { Stop-Process -Id $loopHost.Id -Force -ErrorAction SilentlyContinue } catch { }

            if ($loopLogs.Count -ge 3 -and $loopAlive) {
                Ok 'catcher: one arming covers every later session, not just the first'
            } else {
                Bad 'catcher: one arming covers every later session, not just the first' `
                    "captured $($loopLogs.Count) session(s) from one arming; host still alive: $loopAlive"
            }
        }

        # THE ORDERING TEST, and the reason the three above are not enough.
        #
        # The helper faults on purpose, and a fault breaks cdb in - which runs
        # the command file. So a catcher that arms ONLY when something has
        # already broken in still passes every assertion above. That is exactly
        # the bug that shipped in 2026.09.10: `-g` suppressed the initial break,
        # `-cf` never ran on a healthy attach, and the real crash it was watching
        # for went uncaught with a 5 MB log and no markers at all.
        #
        # Arming must happen BEFORE the first fault, so assert the order.
        $armAt   = $cdTxt.IndexOf('==CW== armed, running')
        $faultAt = $cdTxt.IndexOf('Access violation')
        if ($armAt -ge 0 -and $faultAt -ge 0 -and $armAt -lt $faultAt) {
            Ok 'catcher: it arms on attach, not only once something has faulted'
        } else {
            Bad 'catcher: it arms on attach, not only once something has faulted' `
                "armed at $armAt, first fault at $faultAt - a catcher that needs a fault to arm cannot catch the first one"
        }
    }
}


# ----------------------------------------------- Find-ScriptConflicts.ps1 --
#
# Fixtures are synthetic .reds trees plus a fake redscript log supplying the
# compile ORDER, because order is what every verdict here depends on. Each mod
# is one folder under the scripts dir, exactly as on a real install.

$sconfTool = Join-Path $Root 'skills\cyberwise-conflicts\tools\Find-ScriptConflicts.ps1'

function New-ScriptFixture {
    <# Builds <root>\r6\scripts\<mod>\<file>.reds and a log listing them in the
       given order. Returns the game root. #>
    param($Name, [hashtable[]] $Files)

    $gr  = Join-Path $sandbox $Name
    $sd  = Join-Path $gr 'r6\scripts'
    $ld  = Join-Path $gr 'r6\logs'
    New-Item -ItemType Directory -Path $sd, $ld -Force | Out-Null

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("[INFO] Compiling files in ${sd}:")
    foreach ($f in $Files) {
        $dir = Join-Path $sd $f.Mod
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $dir $f.File) -Value $f.Body -NoNewline
        $lines.Add("$($f.Mod)\$($f.File)")
    }
    $lines.Add("[INFO] Compilation complete")
    Set-Content -LiteralPath (Join-Path $ld 'redscript_rCURRENT.log') -Value ($lines -join "`n") -NoNewline
    $gr
}

# -- a truncated wrap that is OUTERMOST destroys the mods inside it ----------
# Order is the whole finding: 'Truncator' is listed last, so it runs first and
# its missing wrappedMethod() stops the chain before 'Victim' is ever reached.
$g1 = New-ScriptFixture 'sconf-active' @(
    @{ Mod = 'Victim'; File = 'v.reds'; Body = @'
@wrapMethod(PlayerPuppet)
private final func Teardown() -> Void {
  wrappedMethod();
}
'@ },
    @{ Mod = 'Truncator'; File = 't.reds'; Body = @'
@wrapMethod(PlayerPuppet)
private final func Teardown() -> Void {
  let x = 1;
}
'@ }
)
$o1 = Get-AllOutput { & $sconfTool -GameRoot $g1 }
$problems = @(
    if ($o1 -cnotmatch '\[ACTIVE\]') { 'an outermost truncated wrap was not reported ACTIVE' }
    if ($o1 -notmatch 'Victim')     { 'the mod whose wrap never runs was not named' }
)
if ($problems) { Bad 'scriptconflicts: an outermost truncated wrap is reported with its victim' ($problems -join "`n") }
else           { Ok  'scriptconflicts: an outermost truncated wrap is reported with its victim' }

# -- the same two mods in the OTHER order cost only the base-game body -------
# Identical files, reversed compile order. If this also reports ACTIVE then the
# tool is reporting truncations rather than damage, and the order it went to the
# trouble of reading is doing no work.
$g2 = New-ScriptFixture 'sconf-baseonly' @(
    @{ Mod = 'Truncator'; File = 't.reds'; Body = @'
@wrapMethod(PlayerPuppet)
private final func Teardown() -> Void {
  let x = 1;
}
'@ },
    @{ Mod = 'Survivor'; File = 's.reds'; Body = @'
@wrapMethod(PlayerPuppet)
private final func Teardown() -> Void {
  wrappedMethod();
}
'@ }
)
$o2 = Get-AllOutput { & $sconfTool -GameRoot $g2 }
if ($o2 -cmatch '\[ACTIVE\]') {
    Bad 'scriptconflicts: an innermost truncated wrap costs only the base body' `
        'reported ACTIVE, but the truncator is innermost - no mod loses anything'
} else { Ok 'scriptconflicts: an innermost truncated wrap costs only the base body' }

# -- OVERLOADS ARE NOT THE SAME METHOD --------------------------------------
# This is a regression test for a real fabricated finding. Keying on the bare
# method name reported InventoryAdjustmentsHub as truncating its own wrap, when
# it wraps two different overloads of SetData once each. redscript dispatches on
# the full signature, so these must not be treated as one chain.
$g3 = New-ScriptFixture 'sconf-overloads' @(
    @{ Mod = 'Overloader'; File = 'o.reds'; Body = @'
@wrapMethod(TooltipController)
public final func SetData(data: ref<AlphaData>) -> Void {
  let a = 1;
}

@wrapMethod(TooltipController)
public final func SetData(data: ref<BetaData>) -> Void {
  let b = 2;
}
'@ }
)
$o3 = Get-AllOutput { & $sconfTool -GameRoot $g3 }
if ($o3 -cmatch '\[ACTIVE\]') {
    Bad 'scriptconflicts: two overloads are not one wrap chain' `
        'reported ACTIVE - distinct signatures were merged into a single chain'
} else { Ok 'scriptconflicts: two overloads are not one wrap chain' }

# -- two mods replacing the same method: last by order wins, loser is named --
$g4 = New-ScriptFixture 'sconf-replace' @(
    @{ Mod = 'LoserMod'; File = 'l.reds'; Body = @'
@replaceMethod(HudController)
public final func OnUpdate() -> Void {
  let a = 1;
}
'@ },
    @{ Mod = 'WinnerMod'; File = 'w.reds'; Body = @'
@replaceMethod(HudController)
public final func OnUpdate() -> Void {
  let b = 2;
}
'@ }
)
$o4 = Get-AllOutput { & $sconfTool -GameRoot $g4 }
$problems = @(
    if ($o4 -notmatch 'replace-collision')       { 'two mods replacing one method was not reported' }
    if ($o4 -notmatch 'wins: WinnerMod')         { 'the winner was not the last by compile order' }
    if ($o4 -notmatch 'dead: LoserMod')          { 'the losing mod was not named as dead' }
)
if ($problems) { Bad 'scriptconflicts: a replace collision names the winner and the dead' ($problems -join "`n") }
else           { Ok  'scriptconflicts: a replace collision names the winner and the dead' }

# -- wrappedMethod in a COMMENT does not count as calling it ----------------
# The noise stripper exists for this. If comments are not blanked, a mod that
# merely mentions wrappedMethod() in a note reads as correctly composing and its
# truncation is missed - a false NEGATIVE, which is the dangerous direction.
$g5 = New-ScriptFixture 'sconf-comment' @(
    @{ Mod = 'Commenter'; File = 'c.reds'; Body = @'
@wrapMethod(PlayerPuppet)
private final func Teardown() -> Void {
  // this deliberately does not call wrappedMethod() because reasons
  let x = 1;
}
'@ },
    @{ Mod = 'Downstream'; File = 'd.reds'; Body = @'
@wrapMethod(PlayerPuppet)
private final func Teardown() -> Void {
  wrappedMethod();
}
'@ }
)
$o5 = Get-AllOutput { & $sconfTool -GameRoot $g5 -All }
if ($o5 -match 'truncated-wrap') {
    Ok 'scriptconflicts: wrappedMethod named only in a comment is still a truncation'
} else {
    Bad 'scriptconflicts: wrappedMethod named only in a comment is still a truncation' `
        'the mention inside a comment was counted as a real call, so the truncation was missed'
}


# -------------------------------------------- Test-ResourceReferences.ps1 --
#
# The fixture is one .xl plus a fixture archive holding exactly the hashes of
# the paths that are supposed to exist. Everything here is about POSITION in the
# file: the same missing path is a defect in one slot and correct in two others,
# and the first build of this tool reported 617 problems where there were 3.

$refTool = Join-Path $Root 'skills\cyberwise-conflicts\tools\Test-ResourceReferences.ps1'
. (Join-Path $Root 'skills\cyberwise-conflicts\tools\Resolve-ResourcePath.ps1')

$refGame = Join-Path $sandbox 'resrefs'
$refMod  = Join-Path $refGame 'archive\pc\mod'
New-Item -ItemType Directory -Path (Join-Path $refGame 'bin\x64'), $refMod -Force | Out-Null
Set-Content -LiteralPath (Join-Path $refGame 'bin\x64\Cyberpunk2077.exe') 'stub' -NoNewline

# Present in the archive; absent from it. None of these are base-game paths, so
# the only way to "exist" is for the fixture archive to ship them.
$havePatchKey = 'cwtest\mine\present_patch_key.mesh'
$haveLinkKey  = 'cwtest\mine\present_link_key.mesh'
$goneKey      = 'cwtest\missing\absent_patch_key.ent'
$goneValue    = 'cwtest\missing\absent_patch_target.ent'
$goneAlias    = 'cwtest\missing\synthesised_alias.mesh'

New-FixtureArchive -Path (Join-Path $refMod 'cwtest.archive') -Hashes @(
    (Get-ResourceHash $havePatchKey), (Get-ResourceHash $haveLinkKey))
Set-Content -LiteralPath (Join-Path $refMod 'modlist.txt') "cwtest.archive`n" -NoNewline

Set-Content -LiteralPath (Join-Path $refMod 'cwtest.archive.xl') @"
resource:
  patch:
    $havePatchKey :
      - $goneValue
    $goneKey :
      - $havePatchKey
  link:
    $haveLinkKey :
      - $goneAlias
"@

$refOut = Get-AllOutput { & $refTool -GameRoot $refGame }

$problems = @(
    # The one real defect: a patch KEY the mod itself does not ship.
    if ($refOut -notmatch [regex]::Escape($goneKey)) {
        'a patch key that no archive provides was not reported'
    }
    # A patch VALUE is an OPTIONAL compatibility target - a texture mod lists
    # every body variant it supports and patches whichever you have. Reporting
    # these told the user six working mods were broken.
    if ($refOut -match [regex]::Escape($goneValue)) {
        'a missing patch TARGET was reported, but those are optional by design'
    }
    # A link VALUE is an alias ArchiveXL synthesises. It must NOT exist.
    if ($refOut -match [regex]::Escape($goneAlias)) {
        'a link alias was reported as missing, but ArchiveXL creates those'
    }
    # Things the archive does provide must not be called dangling.
    if ($refOut -match [regex]::Escape($havePatchKey) -and $refOut -cmatch 'dead') {
        'a path the fixture archive provides was reported dangling'
    }
)
if ($problems) { Bad 'resourcerefs: only a missing patch KEY is a defect' ($problems -join "`n") }
else           { Ok  'resourcerefs: only a missing patch KEY is a defect' }

# A clean tree must exit 0 and say so, or the tool is useless as a gate.
Set-Content -LiteralPath (Join-Path $refMod 'cwtest.archive.xl') @"
resource:
  patch:
    $havePatchKey :
      - $goneValue
"@
$refOut2 = Get-AllOutput { & $refTool -GameRoot $refGame }
if ($refOut2 -match 'every path named by an .xl exists') {
    Ok 'resourcerefs: a tree with nothing missing reports clean'
} else {
    Bad 'resourcerefs: a tree with nothing missing reports clean' `
        "reported a problem on a fixture whose only absent path is an optional target:`n$refOut2"
}

# A patch key at a real game path the game does NOT ship is as dangling as a
# typo - ArchiveXL finds nothing there. The 2.31 table named such paths, and
# this tool read every name as "base game", so it passed them. Real-table
# paths, so this needs the vendored data.
if (-not (Test-Path -LiteralPath (Join-Path $Root 'skills\cyberwise-conflicts\data\resource-paths-2.51.cwpx'))) {
    Skip 'resourcerefs: a patch key at an unshipped game path is dangling' 'the vendored table is not in this checkout'
} else {
    $cutKey  = 'base\vehicles\cars\v_007_interceptor\v_007_interceptor_flasher.mesh'
    $shipKey = 'base\characters\entities\player\player_wa_fpp.ent'
    Set-Content -LiteralPath (Join-Path $refMod 'cwtest.archive.xl') @"
resource:
  patch:
    $cutKey :
      - $havePatchKey
    $shipKey :
      - $havePatchKey
"@
    $refOut3 = Get-AllOutput { & $refTool -GameRoot $refGame }
    $cutRefBad = @(
        if ($refOut3 -notmatch [regex]::Escape($cutKey)) { "a patch key at an unshipped path was not reported:`n$refOut3" }
        if ($refOut3 -match [regex]::Escape($shipKey))   { 'a patch key the base game ships was reported' }
    )
    if ($cutRefBad) { Bad 'resourcerefs: a patch key at an unshipped game path is dangling' ($cutRefBad -join "`n") }
    else            { Ok  'resourcerefs: a patch key at an unshipped game path is dangling' }
}

# ==================================================================== MO2 =====
#
# Every other tool reads a DEPLOYED game folder, and under MO2 the game folder is
# the base game alone until something launches through the virtual file system.
# Mo2Instance.ps1 rebuilds what the game would see from MO2's own files, and the
# two places that is easy to get backwards are exactly what these pin:
#
#   loose files  - the TOP line of modlist.txt wins, overwrite\ beats everything
#   archives     - the plugin writes the game's modlist.txt bottom-mod-first
#                  unless reverse_archive_load_order is on, and the game then
#                  lets the EARLIER archive win
#
# The fixture is a portable instance, so nothing here depends on, or touches,
# %LOCALAPPDATA%\ModOrganizer.

. (Join-Path $Root 'skills\cyberwise\tools\Mo2Instance.ps1')

function New-FixtureMo2 {
    param(
        [string] $Name,
        [bool]   $Reversed,
        # Lines of the profile's modlist.txt, top (highest priority) first.
        [string[]] $ModList,
        # mod name -> array of relative file paths to create (content = mod name)
        [hashtable] $Files
    )
    $inst = Join-Path $sandbox $Name
    $base = Join-Path $inst 'data'
    New-Item -ItemType Directory -Path (Join-Path $base 'profiles\Main') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $base 'overwrite') -Force | Out-Null
    $game = Join-Path $inst 'game'
    New-Item -ItemType Directory -Path (Join-Path $game 'bin\x64') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $game 'r6\config') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $game 'bin\x64\Cyberpunk2077.exe'), 'stub')
    [IO.File]::WriteAllText((Join-Path $game 'r6\config\base.xml'), 'base game')
    # QSettings' own spellings: @ByteArray(...) around a doubled-backslash path,
    # forward slashes in base_directory, URL-encoded plugin section keys.
    $ini = @(
        '[General]'
        'gameName=Cyberpunk 2077'
        'selected_profile=@ByteArray(Main)'
        ('gamePath=@ByteArray(' + ($game -replace '\\', '\\') + ')')
        '[Settings]'
        ('base_directory=' + ($base -replace '\\', '/'))
        '[Plugins]'
        ('Cyberpunk%202077%20Support%20Plugin\reverse_archive_load_order=' + $(if ($Reversed) { 'true' } else { 'false' }))
    )
    [IO.File]::WriteAllLines((Join-Path $inst 'ModOrganizer.ini'), [string[]]$ini)
    [IO.File]::WriteAllLines((Join-Path $base 'profiles\Main\modlist.txt'),
        [string[]](@('# This file was automatically generated by Mod Organizer.') + $ModList))
    foreach ($mod in $Files.Keys) {
        $root = if ($mod -eq 'overwrite') { Join-Path $base 'overwrite' } else { Join-Path $base "mods\$mod" }
        foreach ($rel in $Files[$mod]) {
            $p = Join-Path $root $rel
            New-Item -ItemType Directory -Path (Split-Path -Parent $p) -Force | Out-Null
            [IO.File]::WriteAllText($p, $mod)
        }
    }
    return $inst
}

$moList = @('+Top Mod', '-Disabled Mod', '+Shared_separator', '+#Hash Named', '+Bottom Mod', '*DLC: Something')
$moFiles = @{
    'Top Mod'       = @('r6\scripts\shared.reds', 'archive\pc\mod\top.archive', 'meta.ini')
    'Disabled Mod'  = @('r6\scripts\shared.reds', 'archive\pc\mod\disabled.archive')
    '#Hash Named'   = @('r6\scripts\hash.reds')
    'Bottom Mod'    = @('r6\scripts\shared.reds', 'r6\scripts\over.reds', 'archive\pc\mod\bottom.archive',
                        'archive\pc\mod\sub\nested.archive')
    'overwrite'     = @('r6\scripts\over.reds')
}
$moRev  = Find-Mo2Instance -Path (New-FixtureMo2 -Name 'mo2-rev'  -Reversed $true  -ModList $moList -Files $moFiles)
$moFwd  = Find-Mo2Instance -Path (New-FixtureMo2 -Name 'mo2-fwd'  -Reversed $false -ModList $moList -Files $moFiles)

$iniBad = @(
    if ($moRev.Profile -ne 'Main')               { "selected_profile read as '$($moRev.Profile)', not Main - @ByteArray() was not unwrapped" }
    if (-not $moRev.GamePath -or $moRev.GamePath -match '\\\\') { "gamePath kept QSettings' doubled backslashes: '$($moRev.GamePath)'" }
    if (-not (Test-Path -LiteralPath (Join-Path $moRev.GamePath 'bin\x64'))) { "gamePath does not resolve to the fixture game: '$($moRev.GamePath)'" }
    if ($moRev.ModsPath -notmatch '\\data\\mods$') { "mods path did not default to base_directory\mods: '$($moRev.ModsPath)'" }
    if (-not $moRev.ArchiveReversed)             { 'reverse_archive_load_order=true was read as off' }
    if ($moFwd.ArchiveReversed)                  { 'reverse_archive_load_order=false was read as on' }
)
if ($iniBad) { Bad 'mo2: the instance ini is read the way QSettings wrote it' ($iniBad -join "`n") }
else         { Ok  'mo2: the instance ini is read the way QSettings wrote it' }

$moMods = @(Get-Mo2ModList -Instance $moRev)
$listBad = @(
    if ($moMods.Count -ne 6) { "expected 6 entries, got $($moMods.Count): $(($moMods.Name) -join ' | ')" }
    if ($moMods[0].Name -ne 'Top Mod' -or $moMods[0].Rank -ne 1) { 'the TOP line is not rank 1' }
    # A mod name may begin with '#'. Only a line with no +/-/* prefix is a comment.
    if (-not ($moMods | Where-Object { $_.Name -eq '#Hash Named' -and $_.Enabled })) { "a mod whose name starts with '#' was dropped as a comment" }
    if (-not ($moMods | Where-Object { $_.Name -eq 'Disabled Mod' -and -not $_.Enabled })) { "'-' was not read as disabled" }
    if (-not ($moMods | Where-Object { $_.Name -eq 'Shared_separator' -and $_.Separator })) { 'a separator was not recognised' }
    if (-not ($moMods | Where-Object { $_.Unmanaged })) { "'*' was not read as unmanaged" }
)
if ($listBad) { Bad 'mo2: modlist.txt is read top-first, keeping every real entry' ($listBad -join "`n") }
else          { Ok  'mo2: modlist.txt is read top-first, keeping every real entry' }

$moView = @{}
Get-Mo2Files -Instance $moRev | ForEach-Object { $moView[$_.RelPath.ToLowerInvariant()] = $_ }
$viewBad = @(
    $s = $moView['r6\scripts\shared.reds']
    if (-not $s) { 'a file three mods ship is missing from the view' }
    elseif ($s.Mod -ne 'Top Mod') { "the top mod did not win a loose file - '$($s.Mod)' did" }
    elseif ((Get-Content -LiteralPath $s.Source -Raw) -ne 'Top Mod') { "the winning Source does not point at the top mod's copy" }
    elseif ($s.Shadowed -contains 'Disabled Mod') { 'a DISABLED mod was counted as shadowed, so it was layered in' }
    elseif ($s.Shadowed -notcontains 'Bottom Mod') { 'the losing enabled mod is not reported as shadowed' }
    if ($moView['r6\scripts\over.reds'].Mod -ne 'overwrite') { 'overwrite\ did not beat every mod' }
    if ($moView.ContainsKey('archive\pc\mod\disabled.archive')) { "a disabled mod's file reached the view" }
    if ($moView.ContainsKey('meta.ini')) { "MO2's own meta.ini was presented as a game file" }
    if (-not $moView.ContainsKey('r6\scripts\hash.reds')) { "the '#'-named mod's files are missing" }
)
if ($viewBad) { Bad 'mo2: loose files resolve top-mod-wins, overwrite above all' ($viewBad -join "`n") }
else          { Ok  'mo2: loose files resolve top-mod-wins, overwrite above all' }

$ordRev = @(Get-Mo2ArchiveOrder -Instance $moRev | ForEach-Object Archive)
$ordFwd = @(Get-Mo2ArchiveOrder -Instance $moFwd | ForEach-Object Archive)
$ordBad = @(
    if (($ordRev -join ',') -ne 'top.archive,bottom.archive') { "reversed: expected top.archive,bottom.archive - got $($ordRev -join ',')" }
    # The plugin's DEFAULT: ascending priority, so the bottom mod's archive is
    # listed first and, earlier-wins, beats the top mod's.
    if (($ordFwd -join ',') -ne 'bottom.archive,top.archive') { "not reversed: expected bottom.archive,top.archive - got $($ordFwd -join ',')" }
    if ($ordRev -contains 'nested.archive') { 'an archive in a subfolder was listed; the plugin only globs archive/pc/mod/*.archive' }
    if ($ordRev -contains 'disabled.archive') { "a disabled mod's archive was listed" }
)
if ($ordBad) { Bad "mo2: archive order follows reverse_archive_load_order, both ways" ($ordBad -join "`n") }
else         { Ok  "mo2: archive order follows reverse_archive_load_order, both ways" }

# meta.ini: the file id lives at `1\fileid`. A writer that put "\f" in a non-raw
# string got a FORM FEED instead - 127 mods on one install - and MO2 then cannot
# say which Nexus file is installed. Reporting that as "no file id" would hide it.
$metaDir = Join-Path $sandbox 'mo2-rev\data\mods\Top Mod'
[IO.File]::WriteAllText((Join-Path $metaDir 'meta.ini'), "[General]`r`nmodid=1727`r`nversion=2.3.6`r`n[installedFiles]`r`n1\modid=1727`r`n1\fileid=132110`r`n")
$metaGood = Get-Mo2ModMeta -Instance $moRev -Mod 'Top Mod'
[IO.File]::WriteAllText((Join-Path $metaDir 'meta.ini'), "[General]`r`nmodid=1727`r`n[installedFiles]`r`n1\modid=1727`r`n1" + [char]12 + "ileid=132110`r`n")
$metaBad1 = Get-Mo2ModMeta -Instance $moRev -Mod 'Top Mod'
$metaBad = @(
    if ($metaGood.ModId -ne 1727 -or $metaGood.FileId -ne 132110) { "a well-formed meta.ini gave modid=$($metaGood.ModId) fileid=$($metaGood.FileId)" }
    if ($metaGood.Corrupt) { 'a well-formed meta.ini was called corrupt' }
    if (-not $metaBad1.Corrupt) { 'a meta.ini with a form feed in it was not flagged' }
    if ($null -ne $metaBad1.FileId) { 'a file id was invented from a corrupt line' }
)
if ($metaBad) { Bad 'mo2: meta.ini ids are read, and a form-feed-corrupted one is flagged' ($metaBad -join "`n") }
else          { Ok  'mo2: meta.ini ids are read, and a form-feed-corrupted one is flagged' }

# The two modbase tools used to REQUIRE vortex.deployment.json, so on MO2 they
# could only throw. With -Mo2Instance they read the profile instead, and the id
# comes from meta.ini rather than a folder name the user may have retyped.
$modbaseInst = New-FixtureMo2 -Name 'mo2-modbase' -Reversed $true `
    -ModList @('+User Mod', '+Lib Mod', '-Gone Mod') `
    -Files @{
        'User Mod' = @('r6\scripts\User\user.reds')
        'Lib Mod'  = @('r6\scripts\Lib\lib.reds')
        'Gone Mod' = @('r6\scripts\Gone\gone.reds')
    }
$mbMods = Join-Path $modbaseInst 'data\mods'
[IO.File]::WriteAllText((Join-Path $mbMods 'Lib Mod\r6\scripts\Lib\lib.reds'), "module Lib.Core`npublic class LibThing {}`n")
[IO.File]::WriteAllText((Join-Path $mbMods 'User Mod\r6\scripts\User\user.reds'), "import Lib.Core.*`n@wrapMethod(PlayerPuppet)`nprotected cb func OnGameAttached() -> Bool { return wrappedMethod(); }`n")
[IO.File]::WriteAllText((Join-Path $mbMods 'Lib Mod\meta.ini'), "[General]`r`nmodid=4242`r`n[installedFiles]`r`n1\modid=4242`r`n1\fileid=99`r`n")
# A folder name that LOOKS like a Vortex id must not beat the recorded one.
Rename-Item -LiteralPath (Join-Path $mbMods 'User Mod') 'User Mod-1234-1-0-1700000000'
$mbList = Join-Path $modbaseInst 'data\profiles\Main\modlist.txt'
[IO.File]::WriteAllText($mbList, ([IO.File]::ReadAllText($mbList) -replace '\+User Mod', '+User Mod-1234-1-0-1700000000'))

$invTool  = Join-Path $Root 'skills\cyberwise-modbase\tools\Get-ModInventory.ps1'
$depTool  = Join-Path $Root 'skills\cyberwise-modbase\tools\Get-ModDependencies.ps1'
$invRows  = @((& $invTool -Mo2Instance $modbaseInst -Json 6>$null) -join "`n" | ConvertFrom-Json)
$depGraph = (& $depTool -Mo2Instance $modbaseInst -Json 6>$null) -join "`n" | ConvertFrom-Json
$lib  = $invRows | Where-Object Source -eq 'Lib Mod'
$user = $invRows | Where-Object Source -like 'User Mod*'
$mbBad = @(
    if (-not $lib) { 'the enabled Lib Mod is missing from the MO2 inventory' }
    elseif ($lib.NexusModId -ne 4242 -or $lib.IdPattern -ne 'mo2-meta') { "Lib Mod's id came from '$($lib.IdPattern)' as $($lib.NexusModId), not meta.ini's 4242" }
    if ($invRows | Where-Object Source -eq 'Gone Mod') { 'a DISABLED mod is in the inventory' }
    if (-not $user) { 'the enabled User Mod is missing from the MO2 inventory' }
    elseif ($null -ne $user.NexusModId) { "a folder name was trusted for an MO2 id: $($user.NexusModId)" }
    $edge = @($depGraph.edges | Where-Object { $_.from -like 'User Mod*' -and $_.to -eq 'Lib Mod' })
    if (-not $edge) { "the import of Lib.Core was not resolved to Lib Mod - edges: $(($depGraph.edges | ForEach-Object { "$($_.from)->$($_.to)" }) -join ', ')" }
    elseif ($edge[0].kind -ne 'hard') { "an import is a HARD edge, reported as '$($edge[0].kind)'" }
    # New-ModStubs sits on the inventory; -Mo2Instance must reach it.
    $stubBundle = Join-Path $sandbox 'mo2-stubs'
    $null = Get-AllOutput { & (Join-Path $Root 'skills\cyberwise-modbase\tools\New-ModStubs.ps1') -Mo2Instance $modbaseInst -Bundle $stubBundle }
    $stubs = @(Get-ChildItem -LiteralPath (Join-Path $stubBundle 'mods') -Filter '*.md' -ErrorAction SilentlyContinue | Where-Object Name -ne 'index.md')
    if ($stubs.Count -ne 2) { "New-ModStubs -Mo2Instance wrote $($stubs.Count) stub(s), expected one per enabled mod (2)" }
)
if ($mbBad) { Bad 'mo2: inventory and dependencies read an MO2 profile, ids from meta.ini' ($mbBad -join "`n") }
else        { Ok  'mo2: inventory and dependencies read an MO2 profile, ids from meta.ini' }

# THE VIEW. Every -GameRoot tool works on it unchanged, so what matters is that
# it is the game's view (winners, overwrite, the archive list the NEXT launch
# would write) and that it is SAFE: a tool writing into it must never reach a
# mod's own file, which a hardlinked script or config would allow.
$viewTool = Join-Path $Root 'skills\cyberwise\tools\Expand-Mo2View.ps1'
$viewInst = New-FixtureMo2 -Name 'mo2-view' -Reversed $true -ModList $moList -Files $moFiles
$viewOut  = Join-Path $sandbox 'mo2-view-out'
$viewLog  = Get-AllOutput { & $viewTool -Out $viewOut -Instance $viewInst }
$vSharedSrc = Join-Path $viewInst 'data\mods\Top Mod\r6\scripts\shared.reds'
$viewBad = @(
    if (-not (Test-Path -LiteralPath (Join-Path $viewOut 'bin\x64\Cyberpunk2077.exe'))) { 'the view has no exe, so every -GameRoot tool will refuse it' }
    if (-not (Test-Path -LiteralPath (Join-Path $viewOut 'r6\config\base.xml'))) { "the base game's r6\config is missing from the view" }
    if (-not (Test-Path -LiteralPath (Join-Path $viewOut 'cyberwise.view.json'))) { 'no cyberwise.view.json, so the view cannot be recognised or safely rebuilt' }
    $vs = Join-Path $viewOut 'r6\scripts\shared.reds'
    if (-not (Test-Path -LiteralPath $vs)) { 'a winning mod file is missing from the view' }
    elseif ((Get-Content -LiteralPath $vs -Raw) -ne 'Top Mod') { "the view holds the wrong mod's copy of a contested file: '$(Get-Content -LiteralPath $vs -Raw)'" }
    else {
        # Write through the view; the mod's own copy must not change.
        [IO.File]::WriteAllText($vs, 'edited in the view')
        if ((Get-Content -LiteralPath $vSharedSrc -Raw) -ne 'Top Mod') { "WRITING INTO THE VIEW CHANGED THE MOD'S OWN FILE - a script was linked, not copied" }
    }
    if ((Get-Content -LiteralPath (Join-Path $viewOut 'r6\scripts\over.reds') -Raw) -ne 'overwrite') { 'overwrite\ did not land on top in the view' }
    $ml = Join-Path $viewOut 'archive\pc\mod\modlist.txt'
    if (-not (Test-Path -LiteralPath $ml)) { 'no archive modlist.txt was generated' }
    elseif (((([IO.File]::ReadAllText($ml)) -split "`n") -join ',') -ne 'top.archive,bottom.archive') { "generated archive order: $(([IO.File]::ReadAllText($ml) -split "`n") -join ',')" }
)
# Same volume (both under the sandbox), so the archive must be a LINK: the
# whole point of linking is that 14 GB is not copied.
$linkInfo = (& fsutil hardlink list (Join-Path $viewOut 'archive\pc\mod\top.archive') 2>$null) -join "`n"
if (($linkInfo -split "`n" | Where-Object { $_ }).Count -lt 2) { $viewBad += 'an archive on the same volume was copied, not hardlinked' }
if ($viewBad) { Bad 'mo2 view: winners and overwrite land, archives link, everything else copies' ($viewBad -join "`n") }
else          { Ok  'mo2 view: winners and overwrite land, archives link, everything else copies' }

# It rebuilds from scratch, so it must refuse to clear a folder it did not make.
$notAView = Join-Path $sandbox 'not-a-view'
New-Item -ItemType Directory -Path $notAView -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $notAView 'precious.txt'), 'keep me')
$refused = $false
try { & $viewTool -Out $notAView -Instance $viewInst *>$null } catch { $refused = $true }
if (-not $refused -or -not (Test-Path -LiteralPath (Join-Path $notAView 'precious.txt'))) {
    Bad 'mo2 view: a non-empty folder it did not build is never cleared' "refused=$refused, precious.txt survives=$(Test-Path -LiteralPath (Join-Path $notAView 'precious.txt'))"
} else { Ok 'mo2 view: a non-empty folder it did not build is never cleared' }

# A log in the view names the VIRTUAL game path. Mapped, a launch is a launch;
# and a launch that FAILED - which writes no "Output successfully saved" line -
# must be reported as the current state, not skipped in favour of the last
# success. Both are real: the second reported READY on a patch day when every
# .reds mod was off.
$viewGameReal = (([IO.File]::ReadAllText((Join-Path $viewOut 'cyberwise.view.json'))) | ConvertFrom-Json).gameRoot
$mapped = ConvertFrom-CwLoggedPath -GameRoot $viewOut -Path (Join-Path $viewGameReal 'r6\cache\final.redscripts')
$logsDir = Join-Path $viewOut 'r6\logs'
New-Item -ItemType Directory -Path $logsDir -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $logsDir 'redscript_r2026-12-07_22-00-00.log'),
    "[INFO - Mon, 7 Dec 2026 21:00:00 -0500] Compiling files in $viewGameReal\r6\scripts:`n[INFO - Mon, 7 Dec 2026 21:00:02 -0500] Compilation complete`n[INFO - Mon, 7 Dec 2026 21:00:02 -0500] Output successfully saved to $viewGameReal\r6\cache\modded\final.redscripts.modded`n")
[IO.File]::WriteAllText((Join-Path $logsDir 'redscript_rCURRENT.log'),
    "[INFO - Tue, 8 Dec 2026 21:38:01 -0500] Compiling files in $viewGameReal\r6\scripts:`n[ERROR - Tue, 8 Dec 2026 21:38:03 -0500] [UNRESOLVED_REF] At x.reds:1:1:`n[ERROR - Tue, 8 Dec 2026 21:38:20 -0500] REDScript compilation has failed.`n")
$readyTool = Join-Path $Root 'skills\cyberwise\tools\Test-InstallReady.ps1'
$readyOut = Get-AllOutput { & $readyTool -GameRoot $viewOut }
$logBad = @(
    if ($mapped -ne (Join-Path $viewOut 'r6\cache\final.redscripts')) { "a logged game path was not rebased onto the view: $mapped" }
    if ((ConvertFrom-CwLoggedPath -GameRoot $viewOut -Path 'X:\elsewhere\f.txt') -ne 'X:\elsewhere\f.txt') { 'a path outside the game was rewritten' }
    if ($readyOut -notmatch '2026-12-08 21:38\) did not complete') { "a FAILED launch newer than the last success was not reported:`n$readyOut" }
    if ($readyOut -match 'compiled cleanly') { 'the readiness check reported the older success as current' }
)
if ($logBad) { Bad 'mo2 view: logged paths map onto the view, and a failed launch is the current state' ($logBad -join "`n") }
else         { Ok  'mo2 view: logged paths map onto the view, and a failed launch is the current state' }

# ============================================================ compile =====
#
# Invoke-ScriptCompile runs the real compiler against the real install, which a
# test cannot. What a test CAN pin is everything around the compiler, and that
# is where every hand-run of it went wrong: what it is pointed at, what it is
# never allowed to write, and how its output is read. -Scc swaps in a stand-in
# that records its arguments and replays a canned log - which also forces the
# CLI route, since a stand-in has no scc_lib.dll.

$compTool = Join-Path $Root 'skills\cyberwise\tools\Invoke-ScriptCompile.ps1'
$cg = Join-Path $sandbox 'compile-game'
foreach ($d in 'r6\scripts\ModA', 'r6\cache', 'red4ext\plugins\Codeware\scripts', 'red4ext\plugins\NativeOnly') {
    New-Item -ItemType Directory -Path (Join-Path $cg $d) -Force | Out-Null
}
[IO.File]::WriteAllText((Join-Path $cg 'r6\scripts\ModA\a.reds'), 'func A() {}')
[IO.File]::WriteAllText((Join-Path $cg 'r6\scripts\ModA\notes.txt'), 'not a source')
[IO.File]::WriteAllText((Join-Path $cg 'r6\cache\final.redscripts'), 'vanilla')
[IO.File]::WriteAllText((Join-Path $cg 'red4ext\plugins\Codeware\scripts\c.reds'), 'module Codeware')
[IO.File]::WriteAllText((Join-Path $cg 'red4ext\plugins\NativeOnly\x.dll'), 'MZ')
# Owners come from a view ledger, so an error can be named by its MO2 mod.
[IO.File]::WriteAllText((Join-Path $cg 'cyberwise.view.json'),
    (@{ schema = 'cyberwise.mo2view/1'; gameRoot = 'X:\elsewhere'; files = @(@{ relPath = 'r6\scripts\ModA\a.reds'; source = 'Mod A (MO2 name)'; how = 'copy' }) } | ConvertTo-Json -Depth 4))
$cgBefore = @(Get-ChildItem -LiteralPath $cg -Recurse -File | ForEach-Object { "$($_.FullName)|$($_.Length)|$($_.LastWriteTimeUtc.Ticks)" })

function New-SccStub {
    param([string] $Name, [string] $Log, [int] $Exit = 0, [switch] $Hang)
    $d = Join-Path $sandbox "scc-$Name"
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $d 'canned.log'), $Log)
    $body = @('@echo off', ('echo %* > "' + (Join-Path $d 'args.txt') + '"'), ('type "' + (Join-Path $d 'canned.log') + '"'))
    if ($Hang) { $body += 'ping -n 60 127.0.0.1 > nul' }
    $body += "exit /b $Exit"
    $stub = Join-Path $d 'scc.cmd'
    [IO.File]::WriteAllLines($stub, [string[]]$body)
    return $stub
}

$cw = Join-Path $sandbox 'compile-work'
$mirror = Join-Path $cw 'r6\scripts'
$failLog = @"
[INFO - Tue, 8 Dec 2026 21:38:01 -0500] Compiling files in $mirror`:
ModA\a.reds
[ERROR - Tue, 8 Dec 2026 21:38:03 -0500] [UNRESOLVED_REF] At $mirror\ModA\a.reds:4:1:
@addMethod(TweakDBManager)
^^^^^^^^^^^^^^^^^^^^^^^^^^
unresolved reference 'TweakDBManager'

[ERROR - Tue, 8 Dec 2026 21:38:03 -0500] [UNRESOLVED_REF] At $mirror\ModA\a.reds:4:1:
@addMethod(TweakDBManager)
^^^^^^^^^^^^^^^^^^^^^^^^^^
unresolved reference 'TweakDBManager'

[ERROR - Tue, 8 Dec 2026 21:38:20 -0500] REDScript compilation has failed.
"@
$stubFail = New-SccStub -Name 'fail' -Log $failLog -Exit 1
$failRes = (& $compTool -GameRoot $cg -Scc $stubFail -WorkDir $cw -Json 6>$null) -join "`n" | ConvertFrom-Json
$stubArgs = [IO.File]::ReadAllText((Join-Path $sandbox 'scc-fail\args.txt'))
$pathsTxt = @(Get-Content -LiteralPath (Join-Path $cw 'paths.txt'))
$cgAfter  = @(Get-ChildItem -LiteralPath $cg -Recurse -File | ForEach-Object { "$($_.FullName)|$($_.Length)|$($_.LastWriteTimeUtc.Ticks)" })
$compBad = @(
    # Trap 1: scc writes its log beside what it compiles. Never the install.
    if (Compare-Object $cgBefore $cgAfter) { 'something under -GameRoot was written or changed' }
    if ($stubArgs -notmatch [regex]::Escape("-compile `"$mirror`"")) { "scc was not pointed at the sandbox mirror: $stubArgs" }
    # Trap 2: the mirror must be called `scripts`, or scc compiles almost nothing.
    if ((Split-Path -Leaf $mirror) -ne 'scripts' -or -not (Test-Path -LiteralPath (Join-Path $mirror 'ModA\a.reds'))) { 'the sources were not mirrored into a folder named scripts' }
    if (Test-Path -LiteralPath (Join-Path $mirror 'ModA\notes.txt')) { 'non-source files were mirrored' }
    # Trap 3: plugin roots with .reds in the paths file; r6\scripts never.
    if ($pathsTxt -notcontains (Join-Path $cg 'red4ext\plugins\Codeware')) { "the Codeware plugin root is missing from the paths file: $($pathsTxt -join '; ')" }
    if ($pathsTxt | Where-Object { $_ -match 'NativeOnly' }) { 'a plugin folder with no .reds was listed' }
    if ($pathsTxt | Where-Object { $_ -match 'r6\\scripts' }) { 'r6\scripts was listed in the paths file - every symbol would be defined twice' }
    if ($failRes.Verdict -ne 'FAILED') { "verdict '$($failRes.Verdict)' for a failing compile" }
    if (@($failRes.Errors).Count -ne 1) { "the same block on the log and console must count once; got $(@($failRes.Errors).Count)" }
    elseif ($failRes.Errors[0].Message -ne "unresolved reference 'TweakDBManager'") { "the message is the block's last line, got '$($failRes.Errors[0].Message)'" }
    elseif ($failRes.Errors[0].Mod -ne 'Mod A (MO2 name)') { "the error was attributed to '$($failRes.Errors[0].Mod)', not the mod in the ledger" }
)
if ($compBad) { Bad 'compile: never writes the install, mirrors to scripts, attributes errors to mods' ($compBad -join "`n") }
else          { Ok  'compile: never writes the install, mirrors to scripts, attributes errors to mods' }

# A stack overflow ends the compile BEFORE any diagnostic: zero errors there is
# not a pass. And a hung compiler - the modal dialog - must be killed and
# called a timeout, promptly, not waited on.
$stubCrash = New-SccStub -Name 'crash' -Log "thread 'main' has overflowed its stack`n" -Exit -1073741571
$crashRes = (& $compTool -GameRoot $cg -Scc $stubCrash -Json 6>$null) -join "`n" | ConvertFrom-Json
$stubHang = New-SccStub -Name 'hang' -Log "[INFO] Compiling`n" -Hang
$hangSw = [Diagnostics.Stopwatch]::StartNew()
$hangRes = (& $compTool -GameRoot $cg -Scc $stubHang -TimeoutSeconds 3 -Json 6>$null) -join "`n" | ConvertFrom-Json
$hangSw.Stop()
$crashBad = @(
    if ($crashRes.Verdict -ne 'CRASHED') { "a stack overflow with no diagnostics was reported as '$($crashRes.Verdict)'" }
    if ($hangRes.Verdict -ne 'TIMEOUT') { "a hung compiler was reported as '$($hangRes.Verdict)'" }
    if ($hangSw.Elapsed.TotalSeconds -gt 30) { "the timeout did not fire promptly: $([int]$hangSw.Elapsed.TotalSeconds)s for a 3s limit" }
    if (Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'cw-compile-*' |
        Where-Object { $_.LastWriteTime -gt (Get-Date).AddMinutes(-2) -and (Test-Path -LiteralPath (Join-Path $_.FullName 'paths.txt')) -and
                       ([IO.File]::ReadAllText((Join-Path $_.FullName 'paths.txt')) -match [regex]::Escape($cg)) }) {
        'a default sandbox was left behind in %TEMP%'
    }
)
if ($crashBad) { Bad 'compile: a stack overflow is CRASHED, a hang is killed as TIMEOUT' ($crashBad -join "`n") }
else           { Ok  'compile: a stack overflow is CRASHED, a hang is killed as TIMEOUT' }

# ============================================================ install =====
#
# Install-Mo2Mod replaces a hand-written installer that put a FORM FEED into the
# fileid line of 127 meta.ini files. So the first thing pinned is the literal
# text MO2 reads; then placement BY RELATION in modlist.txt; then that every
# refusal happens before anything is written.

$instTool = Join-Path $Root 'skills\cyberwise\tools\Install-Mo2Mod.ps1'
if (Test-Mo2Running) {
    Skip 'mo2 install: lays out, records and places a mod; refuses without writing' 'ModOrganizer.exe is running, and the installer rightly refuses to write while it is'
} else {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    function New-FixtureZip {
        param([string] $Name, [string[]] $Files)
        $src = Join-Path $sandbox "zipsrc-$Name"
        foreach ($f in $Files) {
            $p = Join-Path $src $f
            New-Item -ItemType Directory -Path (Split-Path -Parent $p) -Force | Out-Null
            [IO.File]::WriteAllText($p, $f)
        }
        $zip = Join-Path $sandbox "$Name.zip"
        [IO.Compression.ZipFile]::CreateFromDirectory($src, $zip)
        return $zip
    }
    $iInst = New-FixtureMo2 -Name 'mo2-install' -Reversed $true `
        -ModList @('+Patch Mod', '-Patches_separator', '+Base Mod', '-Gameplay_separator') -Files @{}
    $iMo   = Find-Mo2Instance -Path $iInst
    $iList = Join-Path $iInst 'data\profiles\Main\modlist.txt'
    $iVault = Join-Path $sandbox 'install-vault'
    $readList = { @([IO.File]::ReadAllLines($iList) | Where-Object { $_ -match '^[+\-*]' }) }

    # Wrapped one level deep, as half of all mods are.
    $zWrapped = New-FixtureZip 'wrapped' @('Cool Mod\r6\scripts\Cool\cool.reds', 'Cool Mod\readme.txt')
    $null = Get-AllOutput { & $instTool -Archive $zWrapped -Name 'Cool Mod' -Separator 'Gameplay' -NexusModId 1727 -NexusFileId 132110 -Version '2.3.6' -Instance $iInst -BackupVault $iVault }
    $zBare = New-FixtureZip 'bare' @('thing.archive')
    $null = Get-AllOutput { & $instTool -Archive $zBare -Name 'Bare Archive' -WinsOver 'Base Mod' -Instance $iInst -BackupVault $iVault }
    $zLoser = New-FixtureZip 'loser' @('r6\tweaks\l.yaml')
    $null = Get-AllOutput { & $instTool -Archive $zLoser -Name 'Loser Mod' -LosesTo 'Patch Mod' -Instance $iInst -BackupVault $iVault }

    $metaText = [IO.File]::ReadAllText((Join-Path $iMo.ModsPath 'Cool Mod\meta.ini'))
    $order = (& $readList) -join ' | '
    $instBad = @(
        if (-not (Test-Path -LiteralPath (Join-Path $iMo.ModsPath 'Cool Mod\r6\scripts\Cool\cool.reds'))) { 'the wrapper folder was not unwrapped to the game-root layout' }
        if (Test-Path -LiteralPath (Join-Path $iMo.ModsPath 'Cool Mod\readme.txt')) { 'a file outside the game-root folders was installed' }
        if ($metaText.IndexOf([char]12) -ge 0) { 'meta.ini contains a FORM FEED - the exact bug this tool replaces' }
        if ($metaText -notmatch '(?m)^1\\fileid=132110\r?$') { "meta.ini does not carry '1\fileid=132110' literally:`n$metaText" }
        $m = Get-Mo2ModMeta -Instance $iMo -Mod 'Cool Mod'
        if ($m.ModId -ne 1727 -or $m.FileId -ne 132110 -or $m.Version -ne '2.3.6') { "MO2's own reading of meta.ini: modid=$($m.ModId) fileid=$($m.FileId) version=$($m.Version)" }
        if (-not (Test-Path -LiteralPath (Join-Path $iMo.DownloadsPath 'wrapped.zip.meta'))) { 'no download .meta, so MO2 lists the archive as not installed' }
        elseif ([IO.File]::ReadAllText((Join-Path $iMo.DownloadsPath 'wrapped.zip.meta')) -notmatch 'installed=true') { 'the download .meta does not say installed=true' }
        if (-not (Test-Path -LiteralPath (Join-Path $iMo.ModsPath 'Bare Archive\archive\pc\mod\thing.archive'))) { 'a bare .archive was not placed in archive\pc\mod' }
        # Relations, top-first: WinsOver = just above, LosesTo = just below,
        # -Separator = just above the separator line (lowest in its group).
        if ($order -ne '+Patch Mod | +Loser Mod | -Patches_separator | +Bare Archive | +Base Mod | +Cool Mod | -Gameplay_separator') { "placement by relation went wrong: $order" }
        if (@(Get-ChildItem -LiteralPath $iVault -Filter 'modlist.txt.*.bak' -ErrorAction SilentlyContinue).Count -lt 3) { 'modlist.txt was rewritten without a snapshot each time' }
    )
    if ($instBad) { Bad 'mo2 install: lays out, records and places a mod by relation' ($instBad -join "`n") }
    else          { Ok  'mo2 install: lays out, records and places a mod by relation' }

    # Every refusal must leave NOTHING behind: no mod folder, no modlist edit.
    $before = (& $readList) -join '|'
    $zFomod = New-FixtureZip 'fomod' @('fomod\ModuleConfig.xml', 'A\r6\scripts\a.reds', 'B\r6\scripts\b.reds')
    $zTwo   = New-FixtureZip 'tworoots' @('A\r6\scripts\a.reds', 'B\archive\pc\mod\b.archive')
    $cases = @(
        @{ Why = 'a FOMOD';                         Args = @{ Archive = $zFomod;   Name = 'Fomod Mod'; Separator = 'Gameplay' } }
        @{ Why = 'two game-root folders';           Args = @{ Archive = $zTwo;     Name = 'Two Roots'; Separator = 'Gameplay' } }
        @{ Why = 'a name already installed';        Args = @{ Archive = $zWrapped; Name = 'Cool Mod';  Separator = 'Gameplay' } }
        @{ Why = 'an anchor that does not exist';   Args = @{ Archive = $zWrapped; Name = 'Anchorless'; WinsOver = 'No Such Mod' } }
        @{ Why = 'two placements at once';          Args = @{ Archive = $zWrapped; Name = 'Greedy'; Separator = 'Gameplay'; LosesTo = 'Base Mod' } }
    )
    $refuseBad = @()
    foreach ($c in $cases) {
        $threw = $false
        try { $a = $c.Args; & $instTool @a -Instance $iInst -BackupVault $iVault *>$null } catch { $threw = $true }
        if (-not $threw) { $refuseBad += "$($c.Why) was installed instead of refused" }
        if ($c.Args.Name -ne 'Cool Mod' -and (Test-Path -LiteralPath (Join-Path $iMo.ModsPath $c.Args.Name))) { $refuseBad += "$($c.Why): a mod folder was left behind" }
    }
    if (((& $readList) -join '|') -ne $before) { $refuseBad += 'a refused install changed modlist.txt' }
    # -SubPath is the way through a FOMOD once a person has chosen.
    $null = Get-AllOutput { & $instTool -Archive $zFomod -Name 'Fomod B' -SubPath 'B' -Separator 'Gameplay' -Instance $iInst -BackupVault $iVault }
    if (-not (Test-Path -LiteralPath (Join-Path $iMo.ModsPath 'Fomod B\r6\scripts\b.reds'))) { $refuseBad += '-SubPath did not install the chosen FOMOD option' }
    if ($refuseBad) { Bad 'mo2 install: every refusal happens before anything is written' ($refuseBad -join "`n") }
    else            { Ok  'mo2 install: every refusal happens before anything is written' }
}

# ====================================================== nexus status =====
#
# Offline, from a saved payload (-FromJson) - the no-network rule at the top of
# this file. Every case is a shape the live API really returned on 2026-12-08:
#
#   forward chain   Quickhack Fixes 1.3.6 -> 1.3.7 via file_updates
#   BACKWARD link   Weapon Conditioning's MAIN 1.4.4 linked to the OLDER 1.4.2;
#                   a blind walk "updated" the current file to an old one
#   no link at all  an ARCHIVED file whose replacement is simply a new MAIN
#   UPDATE category a live patch file, not an old one
$nsTool = Join-Path $Root 'skills\cyberwise-modbase\tools\Get-NexusModStatus.ps1'
$nsInst = New-FixtureMo2 -Name 'mo2-nexus' -Reversed $true `
    -ModList @('+Forward', '+Backward', '+Archived', '+Patchfile', '+Broken Meta', '+Hand Made', '+Withdrawn', '+Through', '+Dead End') -Files @{
        'Forward' = @('r6\a.txt'); 'Backward' = @('r6\b.txt'); 'Archived' = @('r6\c.txt')
        'Patchfile' = @('r6\d.txt'); 'Broken Meta' = @('r6\e.txt'); 'Hand Made' = @('r6\f.txt')
        'Withdrawn' = @('r6\g.txt'); 'Through' = @('r6\h.txt'); 'Dead End' = @('r6\i.txt')
    }
$nsMods = Join-Path $nsInst 'data\mods'
$writeMeta = { param($mod, $mid, $fid, [switch]$Corrupt)
    $fl = if ($Corrupt) { "1" + [char]12 + "ileid=$fid" } else { "1\fileid=$fid" }
    [IO.File]::WriteAllText((Join-Path $nsMods "$mod\meta.ini"), "[General]`r`nmodid=$mid`r`n[installedFiles]`r`n1\modid=$mid`r`n$fl`r`n") }
& $writeMeta 'Forward' 100 1001
& $writeMeta 'Backward' 200 2004
& $writeMeta 'Archived' 300 3001
& $writeMeta 'Patchfile' 400 4002
& $writeMeta 'Broken Meta' 500 5001 -Corrupt
& $writeMeta 'Withdrawn' 600 6001
& $writeMeta 'Through' 700 7001
& $writeMeta 'Dead End' 800 8001
$f = { param($id, $name, $ver, $cat, $t) @{ file_id = $id; name = $name; version = $ver; category_name = $cat; uploaded_timestamp = $t } }
$nsPayload = @{
    game = 'cyberpunk2077'
    mods = @{
        '100' = @{ mod = @{ name = 'Forward'; status = 'published' }; files = @{
            files = @((& $f 1001 'Fwd' '1.3.6' 'OLD_VERSION' 100), (& $f 1002 'Fwd' '1.3.7' 'MAIN' 200))
            file_updates = @(@{ old_file_id = 1001; new_file_id = 1002 }) } }
        '200' = @{ mod = @{ name = 'Backward'; status = 'published' }; files = @{
            files = @((& $f 2002 'WC' '1.4.2' 'ARCHIVED' 100), (& $f 2003 'WC' '1.4.3' 'ARCHIVED' 150), (& $f 2004 'WC' '1.4.4' 'MAIN' 300))
            file_updates = @(@{ old_file_id = 2004; new_file_id = 2002 }, @{ old_file_id = 2002; new_file_id = 2003 }) } }
        '300' = @{ mod = @{ name = 'Archived'; status = 'published' }; files = @{
            files = @((& $f 3001 'Load Begone' '2.1.1a' 'ARCHIVED' 100), (& $f 3005 'Load Begone' '3.4.0' 'MAIN' 400))
            file_updates = @() } }
        '400' = @{ mod = @{ name = 'Patchfile'; status = 'published' }; files = @{
            files = @((& $f 4001 'Main' '3.0' 'MAIN' 100), (& $f 4002 'Footsteps' '3.0' 'UPDATE' 120))
            file_updates = @() } }
        '500' = @{ mod = @{ name = 'Broken Meta'; status = 'published' }; files = @{ files = @((& $f 5001 'X' '1' 'MAIN' 1)); file_updates = @() } }
        # Quickhack Fixes, 2026-12: MAIN 1.3.6 links forward to a 1.3.7 the author
        # then ARCHIVED ("not something needed"). The link is real and forward in
        # time, but the author withdrew its target; 1.3.6 is what they mean you to have.
        '600' = @{ mod = @{ name = 'Withdrawn'; status = 'published' }; files = @{
            files = @((& $f 6001 'QF' '1.3.6' 'MAIN' 100), (& $f 6002 'QF' '1.3.7' 'ARCHIVED' 200))
            file_updates = @(@{ old_file_id = 6001; new_file_id = 6002 }) } }
        # An old file whose chain runs THROUGH an old version to a live MAIN.
        '700' = @{ mod = @{ name = 'Through'; status = 'published' }; files = @{
            files = @((& $f 7001 'T' '1.0' 'OLD_VERSION' 100), (& $f 7002 'T' '1.1' 'OLD_VERSION' 150), (& $f 7003 'T' '1.2' 'MAIN' 200))
            file_updates = @(@{ old_file_id = 7001; new_file_id = 7002 }, @{ old_file_id = 7002; new_file_id = 7003 }) } }
        # An archived file linked only to another archived file; the live MAIN is unlinked.
        '800' = @{ mod = @{ name = 'Dead End'; status = 'published' }; files = @{
            files = @((& $f 8001 'D' '1.0' 'ARCHIVED' 100), (& $f 8002 'D' '1.1' 'ARCHIVED' 150), (& $f 8005 'D' '2.0' 'MAIN' 300))
            file_updates = @(@{ old_file_id = 8001; new_file_id = 8002 }) } }
    }
    requirements = @{ '100' = @(@{ modId = 400; modName = 'Patchfile'; notes = '' }, @{ modId = 999; modName = 'Not Here'; notes = '' }) }
}
$nsJson = Join-Path $sandbox 'nexus-payload.json'
[IO.File]::WriteAllText($nsJson, ($nsPayload | ConvertTo-Json -Depth 10))
$savedKey = $env:NEXUS_API_KEY; Remove-Item Env:NEXUS_API_KEY -ErrorAction SilentlyContinue
try {
    $nsRows = @((& $nsTool -Mo2Instance $nsInst -FromJson $nsJson -Json 6>$null) -join "`n" | ConvertFrom-Json)
    $nsText = Get-AllOutput { & $nsTool -Mo2Instance $nsInst -FromJson $nsJson -Requirements }
} finally { if ($savedKey) { $env:NEXUS_API_KEY = $savedKey } }
$st = @{}; foreach ($r in $nsRows) { $st[$r.Mod] = $r }
$nsBad = @(
    if ($st['Forward'].State -ne 'superseded' -or $st['Forward'].Detail -notmatch '1\.3\.7') { "forward chain: $($st['Forward'].State) / $($st['Forward'].Detail)" }
    if ($st['Backward'].State -ne 'current') { "a link to an OLDER file was followed: the current MAIN was called '$($st['Backward'].State)' ($($st['Backward'].Detail))" }
    if ($st['Archived'].State -ne 'superseded' -or $st['Archived'].Detail -notmatch '3\.4\.0') { "an ARCHIVED file with no link was not matched to the new MAIN: $($st['Archived'].State) / $($st['Archived'].Detail)" }
    if ($st['Patchfile'].State -ne 'current') { "an UPDATE-category file was called '$($st['Patchfile'].State)'" }
    if ($st['Broken Meta'].State -ne 'unknown' -or $st['Broken Meta'].Detail -notmatch 'corrupt') { "a form-feed meta.ini was not named: $($st['Broken Meta'].State)" }
    if ($st['Hand Made'].State -ne 'no-id') { "a mod with no Nexus id was '$($st['Hand Made'].State)'" }
    if ($st['Withdrawn'].State -ne 'current') { "a live MAIN linked to a file the author ARCHIVED was called '$($st['Withdrawn'].State)' ($($st['Withdrawn'].Detail))" }
    if ($st['Through'].State -ne 'superseded' -or $st['Through'].Detail -notmatch '1\.2') { "a chain through an OLD_VERSION did not reach the live MAIN: $($st['Through'].State) / $($st['Through'].Detail)" }
    if ($st['Dead End'].State -ne 'superseded' -or $st['Dead End'].Detail -notmatch '2\.0' -or $st['Dead End'].Detail -match '1\.1') { "an archived chain ending in another archived file was reported as its replacement: $($st['Dead End'].State) / $($st['Dead End'].Detail)" }
    if ($nsText -notmatch 'Not Here \(#999\)') { 'a declared requirement with no installed mod was not reported' }
    if ($nsText -match 'Patchfile \(#400\)\s+<-') { 'an INSTALLED requirement was reported missing' }
)
if ($nsBad) { Bad 'nexus status: chains only forward, archived files matched to MAIN, offline' ($nsBad -join "`n") }
else        { Ok  'nexus status: chains only forward, archived files matched to MAIN, offline' }


Write-Host ''
if ($script:fail) { Write-Host "$($script:pass) passed, $($script:fail) FAILED" -ForegroundColor Red; exit 1 }
Write-Host "$($script:pass) passed, 0 failed" -ForegroundColor Green
exit 0
