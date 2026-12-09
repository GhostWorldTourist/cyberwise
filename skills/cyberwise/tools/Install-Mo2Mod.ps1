# Install-Mo2Mod.ps1 -- install one mod archive into an MO2 profile, the way MO2 would.
#
#     .\Install-Mo2Mod.ps1 -Archive 'X.zip' -Name 'Muted Markers' -Separator 'Extras'
#     .\Install-Mo2Mod.ps1 -Archive 'X.7z'  -Name 'Fix' -WinsOver 'Some Mod' -NexusModId 1727 -NexusFileId 132110 -Version 2.3.6
#     .\Install-Mo2Mod.ps1 -Archive 'X.zip' -Name 'Y' -Separator 'Gameplay' -SubPath 'Option B'   # one folder of a multi-option archive
#
# ---------------------------------------------------------------------------
# WHY THIS EXISTS
# ---------------------------------------------------------------------------
#
# MO2's installer is a GUI. An assistant working for somebody who said "put X
# back" either asks them to click through it for every mod, or writes the result
# by hand - and by hand it gets one thing wrong per mod, silently. Shipped in
# the hand-written version this replaces, across 127 mods before it was noticed:
#
#   1\fileid=...    written from a non-raw string, so "\f" became a FORM FEED.
#                   MO2 then cannot tell which Nexus file is installed, and
#                   update checks for every one of those mods quietly stop.
#
# So this does the parts that have one right answer, and refuses the parts that
# do not:
#
#   DOES      extract; find the one folder that is laid out like the game root;
#             copy it in; write meta.ini (fileid spelled with a backslash) and the
#             download's .meta; place the mod in modlist.txt by RELATION
#             (-Separator / -WinsOver / -LosesTo), never by a line number.
#   REFUSES   a FOMOD (its options are choices only a person can make - pick one
#             with -SubPath after reading it); an archive with zero or several
#             game-root folders; a name already installed; any write while MO2 is
#             running (it rewrites modlist.txt and meta.ini on exit and would
#             silently revert this).
#
# modlist.txt is backed up through ModFileBackup.ps1 before it is rewritten.
#
# PRIORITY, STATED ONCE: modlist.txt is TOP LINE = HIGHEST PRIORITY, and the
# left pane shows it the other way up. "Wins over X" is the only phrasing here
# that does not depend on which way anybody is looking.
#
#   -Separator S   lowest priority inside S's group - the slot directly under
#                  the separator in the left pane, which is where MO2 itself
#                  puts a mod dropped onto a separator
#   -WinsOver M    directly above M in priority: this mod's files beat M's
#   -LosesTo M     directly below M in priority: M's files beat this mod's

[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Archive,
    [Parameter(Mandatory)] [string] $Name,

    [string] $Separator,
    [string] $WinsOver,
    [string] $LosesTo,

    # Install a folder INSIDE the archive (a FOMOD option, a variant folder).
    [string] $SubPath,

    [int]    $NexusModId,
    [int]    $NexusFileId,
    [string] $Version,

    # Add to the profile unticked.
    [switch] $Disabled,

    [string] $Instance,
    [string] $Mo2Profile,

    # Where ModFileBackup keeps the modlist.txt snapshot. Default: its own vault.
    [string] $BackupVault
)

# --- upstream guard ---------------------------------------------------------
# Advisory, and only that: silent while this copy matches what shipped, one
# short line when it does not, and it never blocks or changes an exit code.
# Rationale, and why it is deliberately not a PreToolUse hook: UpstreamGuard.ps1.
$cwGuard = Join-Path $PSScriptRoot 'UpstreamGuard.ps1'
if (Test-Path -LiteralPath $cwGuard) { try { . $cwGuard; Invoke-CwStartupGuard } catch { } }


$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Mo2Instance.ps1')
. (Join-Path $PSScriptRoot 'ModFileBackup.ps1')

$placements = @($Separator, $WinsOver, $LosesTo | Where-Object { $_ })
if ($placements.Count -ne 1) { throw 'say where it goes: exactly one of -Separator, -WinsOver or -LosesTo' }
if ($Name -match '[\\/:*?"<>|]' -or $Name.EndsWith('_separator')) { throw "'$Name' is not a usable MO2 mod name" }

$Archive = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Archive)
if (-not (Test-Path -LiteralPath $Archive -PathType Leaf)) { throw "no such archive: $Archive" }

$mo = Find-Mo2Instance -Path $Instance -Profile $Mo2Profile
if (Test-Mo2Running) { throw 'MO2 is running. It rewrites modlist.txt and meta.ini when it exits, which would silently undo this. Close it first.' }

$dst = Join-Path $mo.ModsPath $Name
if (Test-Path -LiteralPath $dst) { throw "a mod named '$Name' is already installed at $dst" }

$listPath = Join-Path (Get-Mo2ProfilePath $mo $mo.Profile) 'modlist.txt'
$lines = [System.Collections.Generic.List[string]]::new()
[IO.File]::ReadAllLines($listPath) | ForEach-Object { $lines.Add($_) }

# Resolve the insertion index BEFORE touching anything, so a wrong anchor fails
# with nothing half-done.
function Find-Entry([string] $entry) {
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].Length -gt 1 -and '+-*'.Contains($lines[$i][0]) -and $lines[$i].Substring(1) -eq $entry) { return $i }
    }
    return -1
}
if ($Separator) {
    $at = Find-Entry ($Separator + '_separator')
    if ($at -lt 0) { throw "no separator '$Separator' in profile '$($mo.Profile)'" }
    # Just ABOVE the separator line in the file = lowest priority in its group.
    $insertAt = $at
} elseif ($WinsOver) {
    $at = Find-Entry $WinsOver
    if ($at -lt 0) { throw "no mod '$WinsOver' in profile '$($mo.Profile)'" }
    $insertAt = $at          # before it in the file = higher priority
} else {
    $at = Find-Entry $LosesTo
    if ($at -lt 0) { throw "no mod '$LosesTo' in profile '$($mo.Profile)'" }
    $insertAt = $at + 1      # after it in the file = lower priority
}

# --- extract ---------------------------------------------------------------------
$work = Join-Path ([IO.Path]::GetTempPath()) ('cw-install-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null
try {
    $ext = [IO.Path]::GetExtension($Archive).ToLowerInvariant()
    if ($ext -eq '.zip') {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($Archive, $work)
    } else {
        $sevenZip = @((Join-Path $env:ProgramFiles '7-Zip\7z.exe'), (Get-Command 7z.exe -ErrorAction SilentlyContinue | ForEach-Object Source)) |
            Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
        if (-not $sevenZip) { throw "a $ext archive needs 7-Zip (7z.exe), and none was found" }
        & $sevenZip x -y -bso0 -bsp0 "-o$work" $Archive | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "7-Zip could not extract $Archive (exit $LASTEXITCODE)" }
    }

    $from = $work
    if ($SubPath) {
        $from = Join-Path $work $SubPath
        if (-not (Test-Path -LiteralPath $from -PathType Container)) { throw "no folder '$SubPath' inside the archive" }
    } elseif (@(Get-ChildItem -LiteralPath $work -Recurse -File -Filter 'ModuleConfig.xml').Count) {
        throw 'this is a FOMOD installer: its options are choices only a person can make. Read fomod\ModuleConfig.xml, then re-run with -SubPath set to the chosen option folder.'
    }

    # The folder laid out like the game root: it holds archive\, bin\, r6\,
    # red4ext\, engine\ or mods\. Authors wrap it in a folder named after the
    # mod about half the time; exactly ONE such folder is accepted.
    $rootNames = @('archive', 'bin', 'r6', 'red4ext', 'engine', 'mods')
    $roots = @()
    $queue = @($from)
    while ($queue.Count) {
        $d = $queue[0]; $queue = @($queue | Select-Object -Skip 1)
        $subs = @(Get-ChildItem -LiteralPath $d -Directory)
        if ($subs | Where-Object { $rootNames -contains $_.Name.ToLowerInvariant() }) { $roots += $d; continue }
        $queue += @($subs | ForEach-Object FullName)
    }
    $bareArchives = @(Get-ChildItem -LiteralPath $from -File | Where-Object { $_.Extension -in '.archive', '.xl' })
    if ($roots.Count -eq 0 -and $bareArchives.Count) {
        # Bare .archive files with no folder structure belong in archive\pc\mod.
        $layoutFrom = $null
    } elseif ($roots.Count -ne 1) {
        $found = if ($roots.Count) { ($roots | ForEach-Object { $_.Substring($work.Length).TrimStart('\') }) -join '; ' } else { 'none' }
        throw "expected exactly one folder laid out like the game root, found: $found. Pick one with -SubPath."
    } else { $layoutFrom = $roots[0] }

    # --- install ------------------------------------------------------------------
    New-Item -ItemType Directory -Path $dst -Force | Out-Null
    if ($layoutFrom) {
        foreach ($e in Get-ChildItem -LiteralPath $layoutFrom) {
            if ($rootNames -contains $e.Name.ToLowerInvariant()) { Copy-Item -LiteralPath $e.FullName -Destination $dst -Recurse -Force }
        }
    } else {
        $am = Join-Path $dst 'archive\pc\mod'
        New-Item -ItemType Directory -Path $am -Force | Out-Null
        $bareArchives | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $am -Force }
    }
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

# --- what MO2 records about it -----------------------------------------------------
# Written with explicit `\` characters and CRLF, as MO2 writes them - the bug
# this replaces put "\f" in an escaping string and got a form feed.
$leaf = Split-Path -Leaf $Archive
$bs = [char]92
$meta = @(
    '[General]'
    'gameName=cyberpunk2077'
    "modid=$(if ($NexusModId) { $NexusModId } else { 0 })"
    "version=$Version"
    "newestVersion=$Version"
    "installationFile=$leaf"
    "repository=$(if ($NexusModId) { 'Nexus' } else { '' })"
    'category=""'
    ''
    '[installedFiles]'
)
if ($NexusModId -and $NexusFileId) {
    $meta += "1${bs}modid=$NexusModId"
    $meta += "1${bs}fileid=$NexusFileId"
    $meta += 'size=1'
} else {
    $meta += 'size=0'
}
$utf8 = New-Object Text.UTF8Encoding $false
[IO.File]::WriteAllText((Join-Path $dst 'meta.ini'), (($meta -join "`r`n") + "`r`n"), $utf8)

# The download itself, so MO2's Downloads tab shows it installed.
if (-not (Test-Path -LiteralPath $mo.DownloadsPath)) { New-Item -ItemType Directory -Path $mo.DownloadsPath -Force | Out-Null }
$dl = Join-Path $mo.DownloadsPath $leaf
if ([IO.Path]::GetFullPath($Archive) -ne [IO.Path]::GetFullPath($dl)) { Copy-Item -LiteralPath $Archive -Destination $dl -Force }
$dlMeta = @('[General]', 'gameName=cyberpunk2077', "modID=$(if ($NexusModId) { $NexusModId } else { 0 })",
            "fileID=$(if ($NexusFileId) { $NexusFileId } else { 0 })", "name=$Name", "modName=$Name", "version=$Version",
            'installed=true', 'uninstalled=false', 'paused=false', 'removed=false')
[IO.File]::WriteAllText("$dl.meta", (($dlMeta -join "`r`n") + "`r`n"), $utf8)

# --- modlist.txt, last, after a snapshot ------------------------------------------
$snap = Backup-ModFile -Path $listPath -Note "Install-Mo2Mod: add '$Name'" -Vault $BackupVault
$lines.Insert($insertAt, $(if ($Disabled) { '-' } else { '+' }) + $Name)
[IO.File]::WriteAllText($listPath, (($lines -join "`r`n") + "`r`n"), $utf8)

$layers = @(Get-ChildItem -LiteralPath $dst -Directory | ForEach-Object Name)
Write-Host "installed '$Name' -> $($layers -join ', ')" -ForegroundColor Green
$where = if ($Separator) { "lowest priority in '$Separator'" } elseif ($WinsOver) { "wins over '$WinsOver'" } else { "loses to '$LosesTo'" }
Write-Host "  profile '$($mo.Profile)': $where$(if ($Disabled) { ', unticked' })" -ForegroundColor DarkGray
Write-Host "  modlist.txt snapshot: $($snap.SnapshotId) ($($snap.Snapshot))" -ForegroundColor DarkGray
