# Mo2Instance.ps1 -- read a Mod Organizer 2 instance the way MO2 itself does.
#
#     . .\Mo2Instance.ps1
#     $mo = Find-Mo2Instance                          # the Cyberpunk instance, wherever it is
#     Get-Mo2ModList    -Instance $mo                 # the selected profile, top line first
#     Get-Mo2ModMeta    -Instance $mo -Mod 'Codeware' # Nexus mod id, file id, version
#     Get-Mo2Files      -Instance $mo                 # every file the game would see, and who won it
#     Get-Mo2ArchiveOrder -Instance $mo               # the archive modlist.txt MO2 writes at launch
#
# ---------------------------------------------------------------------------
# WHY THIS EXISTS
# ---------------------------------------------------------------------------
#
# Every tool in this family reads a DEPLOYED game folder: <game>\archive\pc\mod,
# <game>\r6\scripts, <game>\red4ext. Vortex really does put files there. MO2 does
# not. It keeps each mod in its own folder and shows the game a merged view
# (USVFS) only while something is launched through it. With the game closed,
# the game folder holds the base game and nothing else, so every tool here sees
# an unmodded install and reports accordingly - with full confidence.
#
# The answer to "what does the game see" therefore has to be rebuilt from MO2's
# own state, and it has to be rebuilt the way MO2 builds it, because the
# obvious reading is wrong in two separate places:
#
#   1. LOOSE FILES. modlist.txt lists mods TOP LINE = HIGHEST PRIORITY. A file
#      two mods ship comes from the one nearer the top. `overwrite\` sits above
#      every mod.
#
#   2. ARCHIVES. The game, not MO2, decides between archives, and the game reads
#      archive\pc\mod\modlist.txt where EARLIER WINS. The Cyberpunk plugin writes
#      that file at launch from the mod order - in MO2's ascending priority (the
#      BOTTOM mod first) unless `reverse_archive_load_order` is set, in which
#      case the top mod's archives come first. So with the setting OFF, the
#      lowest-priority mod wins every archive conflict: the opposite of how every
#      loose file resolves. Get-Mo2ArchiveOrder applies the setting rather than
#      assuming either answer.
#
# The plugin behaviour is taken from basic_games' game_cyberpunk2077.py, plugin
# 3.0.0 (ModListFileManager.active_mod_paths / modfiles): only ACTIVE mods, only
# `archive/pc/mod/*.archive` at that exact depth, and no file at all when fewer
# than two archives qualify.
#
# Nothing here writes anything. It reads MO2's ini, the profile, and the mods.

# --- upstream guard ---------------------------------------------------------
# Advisory, and only that: silent while this copy matches what shipped, one
# short line when it does not, and it never blocks or changes an exit code.
# Rationale, and why it is deliberately not a PreToolUse hook: UpstreamGuard.ps1.
$cwGuard = Join-Path $PSScriptRoot 'UpstreamGuard.ps1'
if (Test-Path -LiteralPath $cwGuard) { try { . $cwGuard; Invoke-CwStartupGuard } catch { } }


# ------------------------------------------------------------------- ini ----

function ConvertFrom-Mo2IniValue {
    <#
    .SYNOPSIS
        One value from ModOrganizer.ini, as MO2 (Qt's QSettings) meant it.
    .DESCRIPTION
        QSettings wraps some strings as @ByteArray(...) and escapes backslashes,
        so `gamePath=@ByteArray(c:\\games\\Cyberpunk 2077)` is the path
        `c:\games\Cyberpunk 2077`. Read the raw text and you get a path with
        doubled separators that Test-Path happily calls missing.
    #>
    param([string] $Raw)
    $v = $Raw.Trim()
    if ($v -match '^@ByteArray\((.*)\)$') { $v = $Matches[1] }
    if ($v.Length -ge 2 -and $v.StartsWith('"') -and $v.EndsWith('"')) { $v = $v.Substring(1, $v.Length - 2) }
    return ($v -replace '\\\\', '\')
}

function Read-Mo2Ini {
    # section -> key -> value. Keys keep their QSettings spelling (`1\binary`).
    param([Parameter(Mandatory)] [string] $Path)
    $ini = @{}
    $section = ''
    foreach ($line in [IO.File]::ReadAllLines($Path)) {
        if ($line -match '^\s*\[(.+)\]\s*$') { $section = $Matches[1]; continue }
        if ($line -match '^\s*[;#]' -or $line -notmatch '=') { continue }
        $i = $line.IndexOf('=')
        if (-not $ini.ContainsKey($section)) { $ini[$section] = @{} }
        $ini[$section][$line.Substring(0, $i).Trim()] = $line.Substring($i + 1)
    }
    return $ini
}

function Find-Mo2Instance {
    <#
    .SYNOPSIS
        The MO2 instance managing Cyberpunk 2077, with every path resolved.
    .DESCRIPTION
        -Path may be a portable instance (the folder holding ModOrganizer.ini),
        a global instance's folder under %LOCALAPPDATA%\ModOrganizer, or the
        ini itself. Without -Path, every global instance is read and the one
        whose gameName is Cyberpunk 2077 is returned; more than one is an error
        rather than a guess, because the two would disagree about everything.
    #>
    param(
        [string] $Path,
        # Which profile later calls default to. Without it, MO2's own
        # selected_profile - the one it would launch.
        [string] $Profile
    )
    $iniPath = $null
    if ($Path) {
        if (Test-Path -LiteralPath $Path -PathType Leaf) { $iniPath = $Path }
        elseif (Test-Path -LiteralPath (Join-Path $Path 'ModOrganizer.ini')) { $iniPath = Join-Path $Path 'ModOrganizer.ini' }
        else { throw "no ModOrganizer.ini at '$Path'" }
    } else {
        $root = Join-Path $env:LOCALAPPDATA 'ModOrganizer'
        $hits = @()
        if (Test-Path -LiteralPath $root) {
            foreach ($d in Get-ChildItem -LiteralPath $root -Directory) {
                $p = Join-Path $d.FullName 'ModOrganizer.ini'
                if (-not (Test-Path -LiteralPath $p)) { continue }
                $g = (Read-Mo2Ini $p)['General']
                if ($g -and $g['gameName'] -and (ConvertFrom-Mo2IniValue $g['gameName']) -eq 'Cyberpunk 2077') { $hits += $p }
            }
        }
        if ($hits.Count -eq 0) { throw "no MO2 instance for Cyberpunk 2077 under $root. Pass -Path for a portable instance." }
        if ($hits.Count -gt 1) { throw "more than one MO2 instance manages Cyberpunk 2077 - pass -Path: $($hits -join '; ')" }
        $iniPath = $hits[0]
    }

    $ini  = Read-Mo2Ini $iniPath
    $gen  = $ini['General'];  if (-not $gen) { $gen = @{} }
    $set  = $ini['Settings']; if (-not $set) { $set = @{} }
    $plug = $ini['Plugins'];  if (-not $plug) { $plug = @{} }

    # base_directory defaults to the instance folder; the others default to
    # %BASE_DIR%\<name>, and any of them may spell %BASE_DIR% out explicitly.
    $instDir = Split-Path -Parent $iniPath
    $base = if ($set['base_directory']) { ConvertFrom-Mo2IniValue $set['base_directory'] } else { $instDir }
    $base = [IO.Path]::GetFullPath(($base -replace '/', '\'))
    $resolve = {
        param([string] $key, [string] $default)
        $v = if ($set[$key]) { ConvertFrom-Mo2IniValue $set[$key] } else { "%BASE_DIR%\$default" }
        $v = ($v -replace '%BASE_DIR%', $base) -replace '/', '\'
        [IO.Path]::GetFullPath($v)
    }

    # Plugin settings are stored URL-encoded: `Cyberpunk%202077%20Support%20Plugin\x=true`.
    $setting = {
        param([string] $name, [bool] $default)
        $k = 'Cyberpunk%202077%20Support%20Plugin\' + $name
        if ($plug.ContainsKey($k)) { return ((ConvertFrom-Mo2IniValue $plug[$k]) -eq 'true') }
        return $default
    }

    $selected = if ($gen['selected_profile']) { ConvertFrom-Mo2IniValue $gen['selected_profile'] } else { 'Default' }
    $game     = if ($gen['gamePath']) { [IO.Path]::GetFullPath(((ConvertFrom-Mo2IniValue $gen['gamePath']) -replace '/', '\')) } else { $null }

    [pscustomobject]@{
        IniPath          = $iniPath
        GameName         = if ($gen['gameName']) { ConvertFrom-Mo2IniValue $gen['gameName'] } else { $null }
        GamePath         = $game
        BaseDirectory    = $base
        ModsPath         = & $resolve 'mod_directory'       'mods'
        ProfilesPath     = & $resolve 'profiles_directory'  'profiles'
        OverwritePath    = & $resolve 'overwrite_directory' 'overwrite'
        DownloadsPath    = & $resolve 'download_directory'  'downloads'
        SelectedProfile  = $selected
        Profile          = if ($Profile) { $Profile } else { $selected }
        # The plugin's defaults when the key has never been written.
        ArchiveReversed  = & $setting 'reverse_archive_load_order' $false
        EnforceArchiveOrder = & $setting 'enforce_archive_load_order' $false
        RedmodReversed   = & $setting 'reverse_redmod_load_order' $false
    }
}

# --------------------------------------------------------------- profile ----

function Get-Mo2ProfilePath {
    param([Parameter(Mandatory)] $Instance, [string] $Profile)
    if (-not $Profile) { $Profile = $Instance.Profile }
    $p = Join-Path $Instance.ProfilesPath $Profile
    if (-not (Test-Path -LiteralPath (Join-Path $p 'modlist.txt'))) {
        $have = @(Get-ChildItem -LiteralPath $Instance.ProfilesPath -Directory -ErrorAction SilentlyContinue | ForEach-Object Name)
        throw "no profile '$Profile' in $($Instance.ProfilesPath). Profiles: $($have -join ', ')"
    }
    return $p
}

function Get-Mo2ModList {
    <#
    .SYNOPSIS
        The profile's mods, TOP LINE FIRST - highest priority first.
    .DESCRIPTION
        Each entry: Name, Enabled, Separator, Unmanaged, Rank (1 = top).
        `+` enabled, `-` disabled, `*` unmanaged (DLC and the like, which MO2
        lists but does not install). Every MO2 entry carries one of those three
        prefixes, so a line without one is not an entry - the header comment
        MO2 writes is the usual case. Nothing else is skipped: a mod NAME may
        start with any character at all, including '#'.
    #>
    param([Parameter(Mandatory)] $Instance, [string] $Profile)
    $file = Join-Path (Get-Mo2ProfilePath $Instance $Profile) 'modlist.txt'
    $rank = 0
    foreach ($line in [IO.File]::ReadAllLines($file)) {
        if ($line.Length -lt 2) { continue }
        $c = $line[0]
        if ($c -ne '+' -and $c -ne '-' -and $c -ne '*') { continue }
        $name = $line.Substring(1)
        $rank++
        [pscustomobject]@{
            Name      = $name
            Enabled   = ($c -eq '+')
            Unmanaged = ($c -eq '*')
            Separator = $name.EndsWith('_separator')
            Rank      = $rank
        }
    }
}

function Get-Mo2ModMeta {
    <#
    .SYNOPSIS
        What meta.ini says a mod is: Nexus mod id, file id, version, archive.
    .DESCRIPTION
        FileId comes from `[installedFiles] 1\fileid=`. A hand-written meta.ini
        that put `\f` inside a non-raw string got a FORM FEED there instead of a
        backslash-f, and MO2 then cannot tell which file is installed; that case
        is reported as Corrupt rather than silently returning no file id.
    #>
    param([Parameter(Mandatory)] $Instance, [Parameter(Mandatory)] [string] $Mod)
    $p = Join-Path (Join-Path $Instance.ModsPath $Mod) 'meta.ini'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    $text = [IO.File]::ReadAllText($p)
    $ini  = Read-Mo2Ini $p
    $g    = $ini['General'];        if (-not $g) { $g = @{} }
    $f    = $ini['installedFiles']; if (-not $f) { $f = @{} }
    $num  = { param($v) if ($v -and ($v.Trim() -match '^\d+$')) { [int]$v.Trim() } else { $null } }
    [pscustomobject]@{
        Mod              = $Mod
        ModId            = & $num $g['modid']
        FileId           = & $num $f['1\fileid']
        Version          = if ($g['version']) { $g['version'].Trim() } else { $null }
        InstallationFile = if ($g['installationFile']) { ConvertFrom-Mo2IniValue $g['installationFile'] } else { $null }
        Corrupt          = $text.IndexOf([char]12) -ge 0
    }
}

# ------------------------------------------------------- what the game sees --

function Get-Mo2Files {
    <#
    .SYNOPSIS
        Every file the game would see through MO2, each with the mod it came
        from - the loose-file half of USVFS.
    .DESCRIPTION
        One row per virtual path: RelPath (backslashed, as on disk), Mod (or
        'overwrite'), Source (the real file), and Shadowed - the lower mods that
        ship the same path and lose it. Mods are layered bottom-up and the
        overwrite folder last, so the top-most claimant wins, exactly as the
        left-pane priority says.

        This is the LOOSE layer only. Two archives with different names are two
        files here; which of them wins a resource inside is the game's call -
        see Get-Mo2ArchiveOrder.
    #>
    param(
        [Parameter(Mandatory)] $Instance,
        [string] $Profile,
        # Leave overwrite\ out. It collects logs and caches the game wrote, which
        # matters for "what is on disk" and is noise for "what did mods ship".
        [switch] $NoOverwrite
    )
    $layers = @(Get-Mo2ModList $Instance $Profile | Where-Object { $_.Enabled -and -not $_.Separator })
    [array]::Reverse($layers)     # bottom (lowest priority) first
    $sources = @($layers | ForEach-Object { @{ Mod = $_.Name; Root = Join-Path $Instance.ModsPath $_.Name } })
    if (-not $NoOverwrite) { $sources += @{ Mod = 'overwrite'; Root = $Instance.OverwritePath } }

    $view = @{}
    foreach ($s in $sources) {
        if (-not (Test-Path -LiteralPath $s.Root)) { continue }
        $rootLen = $s.Root.TrimEnd('\').Length + 1
        foreach ($f in [IO.Directory]::EnumerateFiles($s.Root, '*', [IO.SearchOption]::AllDirectories)) {
            $rel = $f.Substring($rootLen)
            # MO2's own bookkeeping, never shown to the game.
            if ($s.Mod -ne 'overwrite' -and $rel -eq 'meta.ini') { continue }
            $k = $rel.ToLowerInvariant()
            $shadow = @()
            if ($view.ContainsKey($k)) { $shadow = @($view[$k].Shadowed) + $view[$k].Mod }
            $view[$k] = [pscustomobject]@{ RelPath = $rel; Mod = $s.Mod; Source = $f; Shadowed = $shadow }
        }
    }
    return $view.Values
}

function Get-Mo2ArchiveOrder {
    <#
    .SYNOPSIS
        The archive\pc\mod\modlist.txt the Cyberpunk plugin writes at launch,
        rebuilt from the profile: archive file names, EARLIEST (winning) first.
    .DESCRIPTION
        Mirrors plugin 3.0.0. Only ENABLED mods; only *.archive directly in
        archive\pc\mod (an archive in a subfolder still loads, but is never
        listed, so it sorts after every listed one); mods walked in ascending
        priority, or descending when reverse_archive_load_order is on. Each row
        names the mod, so a finding can be stated as something the user can
        find in their own left pane.
    #>
    param([Parameter(Mandatory)] $Instance, [string] $Profile)
    $mods = @(Get-Mo2ModList $Instance $Profile | Where-Object { $_.Enabled -and -not $_.Separator })
    # Get-Mo2ModList is top-first, which IS the reversed order. Ascending
    # priority - the plugin's default - is the bottom mod first.
    if (-not $Instance.ArchiveReversed) { [array]::Reverse($mods) }
    $pos = 0
    foreach ($m in $mods) {
        $dir = Join-Path (Join-Path $Instance.ModsPath $m.Name) 'archive\pc\mod'
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        # NOT Sort-Object. The plugin takes Path.glob's order, which is the
        # directory's own enumeration order - on NTFS an ordinal, upper-cased
        # sort in which 'S' (0x53) comes before '_' (0x5F). A culture sort puts
        # '_' first, and reordered raid_zipped_bot / raid_zippedsuit on the
        # install this was checked against.
        foreach ($a in [IO.Directory]::EnumerateFiles($dir, '*.archive')) {
            $leaf = [IO.Path]::GetFileName($a)
            # EnumerateFiles' 3-char-extension rule also matches '*.archive~' etc.
            if (-not $leaf.EndsWith('.archive', [StringComparison]::OrdinalIgnoreCase)) { continue }
            $pos++
            [pscustomobject]@{ Position = $pos; Archive = $leaf; Mod = $m.Name; Path = $a }
        }
    }
}

function ConvertFrom-CwLoggedPath {
    <#
    .SYNOPSIS
        A path a log recorded, mapped onto the folder actually being read.
    .DESCRIPTION
        Under MO2 the game believes it lives in the REAL game folder, so its
        logs say `Output successfully saved to C:\...\Cyberpunk 2077\r6\cache\
        final.redscripts` - a virtual path, whose file MO2 really redirected
        into overwrite\. Read against an Expand-Mo2View folder, that path points
        outside the view: a launch looks like a compile test, and the bundle it
        names is the unmodded base-game one.

        When -GameRoot is a view (cyberwise.view.json inside), a path under the
        view's recorded game root is rebased onto the view. Anything else comes
        back unchanged, so callers can run every logged path through this.
    #>
    param([string] $GameRoot, [string] $Path)
    if (-not $Path -or -not $GameRoot) { return $Path }
    $marker = Join-Path $GameRoot 'cyberwise.view.json'
    if (-not (Test-Path -LiteralPath $marker)) { return $Path }
    try {
        $real = ([IO.File]::ReadAllText($marker) | ConvertFrom-Json).gameRoot
        if (-not $real) { return $Path }
        $realFull = [IO.Path]::GetFullPath($real).TrimEnd('\') + '\'
        $full = [IO.Path]::GetFullPath($Path)
        if ($full.StartsWith($realFull, [StringComparison]::OrdinalIgnoreCase)) {
            return (Join-Path $GameRoot $full.Substring($realFull.Length))
        }
    } catch { }
    return $Path
}

function Test-Mo2Running {
    # MO2 holds the profile open and rewrites modlist.txt and meta.ini on exit,
    # so anything written while it runs is silently reverted. Writers check this.
    return [bool](Get-Process -Name 'ModOrganizer' -ErrorAction SilentlyContinue)
}
