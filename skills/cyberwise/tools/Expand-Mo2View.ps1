# Expand-Mo2View.ps1 -- lay an MO2 profile out as a game folder every tool can read.
#
#     .\Expand-Mo2View.ps1 -Out 'D:\cw-view'                      # selected profile
#     .\Expand-Mo2View.ps1 -Out 'D:\cw-view' -Mo2Profile 'Core'
#     .\Expand-Mo2View.ps1 -Out 'D:\cw-view' -Instance 'D:\MO2'   # portable instance
#
# then point any -GameRoot tool at it:
#
#     .\Repair-LoadOrder.ps1     -GameRoot 'D:\cw-view'
#     .\Find-ScriptConflicts.ps1 -GameRoot 'D:\cw-view'
#     .\Invoke-ScriptCompile.ps1 -GameRoot 'D:\cw-view'
#
# ---------------------------------------------------------------------------
# WHY THIS EXISTS
# ---------------------------------------------------------------------------
#
# Every tool in this family takes -GameRoot and reads what is deployed there.
# Under MO2 nothing is deployed: with the game closed the game folder is the
# base game alone, so every one of those tools reports an unmodded install. The
# merged view MO2 shows the game exists only inside its virtual file system,
# only while something runs through it.
#
# This writes that merged view to disk, from Mo2Instance.ps1's reading of the
# profile, so the existing tools work unchanged instead of each growing an MO2
# mode of its own:
#
#   base game  - the files tools actually read: the exe (the gate every tool
#                checks, and its version), r6\config, r6\cache and
#                engine\config. Not archive\pc\content - 70+ GB nobody reads.
#   mods       - every enabled mod, layered bottom-up, top-most wins.
#   overwrite  - last, as MO2 layers it: the logs and caches the game wrote.
#   modlist    - archive\pc\mod\modlist.txt as the Cyberpunk plugin WOULD
#                write it at the next launch, from the current order and the
#                reverse_archive_load_order setting. Not the one left over
#                from the last launch, which predates any change since.
#
# ---------------------------------------------------------------------------
# WHAT IS LINKED AND WHAT IS COPIED - THE SAFETY RULE
# ---------------------------------------------------------------------------
#
# A hardlink is the same file under a second name. A tool that writes to a
# linked file - Repair-LoadOrder rewriting modlist.txt, a backup helper, a
# config edit - would write straight into the MO2 mod it came from, through a
# folder that looked like a scratch copy. So:
#
#   *.archive        LINKED. 14 GB of the 14.3 GB on the install this was built
#                    against, and no tool in the family writes to an archive.
#   everything else  COPIED. Scripts, configs, logs, DLLs: a few hundred MB.
#
# A link needs the view on the same volume as the mods folder. On another
# volume the archives are copied only with -CopyArchives, and are otherwise
# left out with a warning, because a silent 14 GB copy is not a default.
#
# The view is rebuilt from scratch every run. It refuses to clear a folder
# that it did not create (no cyberwise.view.json inside), because the one
# thing worse than a stale view is a wrong -Out that pointed at real data.

[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Out,

    # MO2 instance: a portable instance folder, or omit to find the global
    # Cyberpunk instance under %LOCALAPPDATA%\ModOrganizer.
    [string] $Instance,
    [string] $Mo2Profile,

    # The game folder, when MO2's ini does not say (or says the wrong one).
    [string] $GameRoot,

    # Copy archives when the view cannot be on the mods volume. Slow and large.
    [switch] $CopyArchives
)

# --- upstream guard ---------------------------------------------------------
# Advisory, and only that: silent while this copy matches what shipped, one
# short line when it does not, and it never blocks or changes an exit code.
# Rationale, and why it is deliberately not a PreToolUse hook: UpstreamGuard.ps1.
$cwGuard = Join-Path $PSScriptRoot 'UpstreamGuard.ps1'
if (Test-Path -LiteralPath $cwGuard) { try { . $cwGuard; Invoke-CwStartupGuard } catch { } }


$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Mo2Instance.ps1')

$mo = Find-Mo2Instance -Path $Instance -Profile $Mo2Profile
if (-not $GameRoot) { $GameRoot = $mo.GamePath }
if (-not $GameRoot -or -not (Test-Path -LiteralPath (Join-Path $GameRoot 'bin\x64\Cyberpunk2077.exe'))) {
    throw "no Cyberpunk2077.exe under '$GameRoot'. Pass -GameRoot."
}

$Out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Out)
$marker = Join-Path $Out 'cyberwise.view.json'

# Never clear a folder this tool did not make.
if (Test-Path -LiteralPath $Out) {
    $existing = @(Get-ChildItem -LiteralPath $Out -Force)
    if ($existing.Count -and -not (Test-Path -LiteralPath $marker)) {
        throw "'$Out' is not empty and is not a view this tool built (no cyberwise.view.json). Refusing to clear it - pick an empty or new folder."
    }
    # Deleting a hardlink removes a name, not the file - the mod's own copy is
    # untouched. Remove-Item on a directory tree of links is therefore safe.
    if ($existing.Count) { Remove-Item -LiteralPath $Out -Recurse -Force }
}
New-Item -ItemType Directory -Path $Out -Force | Out-Null

$sameVolume = ([IO.Path]::GetPathRoot($Out)).TrimEnd('\') -eq ([IO.Path]::GetPathRoot($mo.ModsPath)).TrimEnd('\')

$ledger  = New-Object System.Collections.Generic.List[object]
$stats   = @{ linked = 0; copied = 0; skipped = 0; bytesCopied = [long]0 }

function Add-ViewFile {
    param([string] $Rel, [string] $Source, [string] $Owner)
    $dst = Join-Path $Out $Rel
    $dir = Split-Path -Parent $dst
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $isArchive = $Rel.EndsWith('.archive', [StringComparison]::OrdinalIgnoreCase)
    if ($isArchive -and $sameVolume) {
        New-Item -ItemType HardLink -Path $dst -Target $Source -Force | Out-Null
        $stats.linked++
        $how = 'link'
    } elseif ($isArchive -and -not $CopyArchives) {
        $stats.skipped++
        $how = 'omitted'
    } else {
        Copy-Item -LiteralPath $Source -Destination $dst -Force
        $stats.copied++
        $stats.bytesCopied += (New-Object IO.FileInfo $Source).Length
        $how = 'copy'
    }
    $ledger.Add([pscustomobject]@{ relPath = $Rel; source = $Owner; how = $how })
}

# --- base game: only what tools read ----------------------------------------
$baseSets = @(
    @{ Rel = 'bin\x64\Cyberpunk2077.exe'; Recurse = $false }
    @{ Rel = 'r6\config';                 Recurse = $true  }
    @{ Rel = 'r6\cache';                  Recurse = $true  }
    @{ Rel = 'engine\config';             Recurse = $true  }
)
foreach ($b in $baseSets) {
    $src = Join-Path $GameRoot $b.Rel
    if (-not (Test-Path -LiteralPath $src)) { continue }
    if (-not $b.Recurse) { Add-ViewFile $b.Rel $src '<base game>'; continue }
    $len = $GameRoot.TrimEnd('\').Length + 1
    foreach ($f in [IO.Directory]::EnumerateFiles($src, '*', [IO.SearchOption]::AllDirectories)) {
        Add-ViewFile $f.Substring($len) $f '<base game>'
    }
}

# --- mods, then overwrite: Get-Mo2Files has already resolved the winners ----
# A base-game file a mod also ships is replaced by the mod's, as USVFS would.
$files = @(Get-Mo2Files -Instance $mo)
foreach ($f in $files) {
    $dst = Join-Path $Out $f.RelPath
    if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Force }
    Add-ViewFile $f.RelPath $f.Source $f.Mod
}

# --- the archive modlist the NEXT launch would write --------------------------
$order = @(Get-Mo2ArchiveOrder -Instance $mo)
$mlPath = Join-Path $Out 'archive\pc\mod\modlist.txt'
if (Test-Path -LiteralPath $mlPath) { Remove-Item -LiteralPath $mlPath -Force }
if ($order.Count -ge 2) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $mlPath) -Force | Out-Null
    # The plugin writes the names joined by "\n", no trailing newline.
    [IO.File]::WriteAllText($mlPath, (($order | ForEach-Object Archive) -join "`n"), (New-Object Text.UTF8Encoding $false))
}

$view = [pscustomobject]@{
    schema         = 'cyberwise.mo2view/1'
    builtAt        = (Get-Date).ToString('s')
    instance       = $mo.IniPath
    profile        = $mo.Profile
    gameRoot       = $GameRoot
    archiveReversed = $mo.ArchiveReversed
    archivesLinked = $sameVolume
    files          = $ledger
}
[IO.File]::WriteAllText($marker, ($view | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $false))

$mods = @($files | Where-Object { $_.Mod -ne 'overwrite' } | ForEach-Object Mod | Sort-Object -Unique)
Write-Host "MO2 view of '$($mo.Profile)' -> $Out" -ForegroundColor Cyan
Write-Host ("  {0} mod(s), {1} file(s): {2} linked, {3} copied ({4:N0} MB)" -f $mods.Count, $ledger.Count, $stats.linked, $stats.copied, ($stats.bytesCopied / 1MB))
Write-Host ("  archive load order: {0} archive(s), {1}" -f $order.Count, $(if ($mo.ArchiveReversed) { 'top mod first (reverse_archive_load_order on)' } else { 'BOTTOM mod first - the plugin default, reverse_archive_load_order off' })) -ForegroundColor DarkGray
if ($stats.skipped) {
    Write-Warning ("{0} archive(s) were left out: '{1}' is not on the same volume as the mods folder, so they cannot be linked. Put the view on {2}, or pass -CopyArchives. Archive-reading tools will see none of them." -f $stats.skipped, $Out, ([IO.Path]::GetPathRoot($mo.ModsPath)))
}
Write-Host '  every file except archives is a COPY - writing into the view never touches a mod.' -ForegroundColor DarkGray
