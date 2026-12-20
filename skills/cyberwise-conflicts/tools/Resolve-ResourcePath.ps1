# Resolve-ResourcePath.ps1 -- turn archive hashes into file paths, and back.
#
#     . .\Resolve-ResourcePath.ps1
#     Resolve-ResourceHash 0x4C8E...        # -> base\characters\...\skin_d.xbm
#     Test-ResourceShipped 0x4C8E...        # -> $true / $false / $null
#     Get-ResourceHash 'base\characters\player\player.ent'
#
# WHY THIS EXISTS
#
# A `.archive` indexes its contents by 64-bit hashes and carries no path strings,
# so every conflict report this family produces has been able to say HOW MANY
# files a mod loses and never WHICH. That is a direct violation of the family's
# own rule - always dereference an internal name to something the user can act on
# - and it is the difference between "Preem Skin loses 3 of 16 files" and "Preem
# Skin loses the torso diffuse to MaterialGirl".
#
# The lookup table is vendored: 760,449 paths for 2.51 + Phantom Liberty, from
# VanStorm's resource-path database (CC BY 4.0, see data/ATTRIBUTION.md).
#
# KNOWN IS NOT SHIPPED
#
# 207,520 of those paths are real CDPR paths the game does NOT ship in 2.51:
# cut content, dev-only assets, the source files cooked assets were built from,
# and files a patch removed. A hit from Resolve-ResourceHash means "this hash
# has a name", nothing more. Whether the base game HAS the file is
# Test-ResourceShipped. The 2.31 table had no such distinction, and two tools
# read every hit as "the game has this" - see data/ATTRIBUTION.md.
#
# WHAT IT COSTS AND WHY IT IS SHAPED THIS WAY
#
# The upstream data is an 79 MB SQLite file, and reading SQLite means shipping a
# database engine. The vendored form is 11 MB, front-coded and deflated, and
# needs nothing but seek-and-read - which is the only reason this is a script
# rather than a dependency. Format and rebuild instructions:
# tools/Build-ResourcePathIndex.py at the repo root.
#
# First call decompresses to %LOCALAPPDATA%\cyberwise\cache (23 MB) and later
# calls memory-map that. Nothing is written to the game install.

# --- upstream guard ---------------------------------------------------------
# Advisory, and only that: silent while this copy matches what shipped, one
# short line when it does not, and it never blocks or changes an exit code.
# Rationale, and why it is deliberately not a PreToolUse hook: UpstreamGuard.ps1.
$cwGuard = Join-Path $PSScriptRoot '..\..\cyberwise\tools\UpstreamGuard.ps1'
if (Test-Path -LiteralPath $cwGuard) { try { . $cwGuard; Invoke-CwStartupGuard } catch { } }

$script:CWPX = $null

# Top bit of a hash entry's ordinal: path known, file not shipped in this
# table's game version. CWPX1 files never set it, so masking is always safe.
$script:CwpxUnshipped = [uint32]2147483648
$script:CwpxOrdinal   = [uint32]2147483647

function Get-ResourceHash {
    <#
    .SYNOPSIS
        FNV-1a 64-bit of a resource path, the way the archives compute it.
    .DESCRIPTION
        UTF-8 bytes of the path with BACKSLASH separators and no null
        terminator. Forward slashes hash to something else entirely, which is a
        silent wrong answer rather than an error, so they are normalised here.
    #>
    param([Parameter(Mandatory)][string] $Path)

    # BigInteger with an explicit mask, because POWERSHELL DOES NOT WRAP.
    # `[uint64] * [uint64]` promotes to double on overflow and then fails the
    # cast - so the naive loop produced 0xCBF29CE484222337 for every path, which
    # is the offset basis XORed once and nothing else. FNV is defined on
    # wrapping 64-bit arithmetic; masking each round is that definition.
    $mask = [bigint]::Pow(2, 64) - 1
    $h = [bigint]14695981039346656037
    $prime = [bigint]1099511628211
    foreach ($b in [Text.Encoding]::UTF8.GetBytes(($Path -replace '/', '\'))) {
        $h = ($h -bxor [bigint]$b)
        $h = ($h * $prime) -band $mask
    }
    return [uint64]$h
}

function Get-ResourcePathIndex {
    <#
    .SYNOPSIS
        Load the vendored index, decompressing to a cache on first use.
    #>
    param([string] $IndexPath)

    if ($script:CWPX) { return $script:CWPX }

    if (-not $IndexPath) {
        $IndexPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'data\resource-paths-2.51.cwpx'
    }
    if (-not (Test-Path -LiteralPath $IndexPath)) {
        Write-Warning "No resource-path index at $IndexPath - hashes cannot be named."
        return $null
    }

    # Decompressed once into a cache: 23 MB of index is cheap on disk and
    # expensive to inflate on every call. Keyed by the source file's write time,
    # size AND path, so a rebuilt index is picked up rather than silently
    # ignored. Write time alone (to the second) was the key once, and two
    # different indexes written in the same second shared one cache: the second
    # silently answered with the first one's contents.
    $src   = Get-Item -LiteralPath $IndexPath
    $stamp = '{0}-{1}-{2:x16}' -f $src.LastWriteTimeUtc.ToString('yyyyMMddHHmmssfff'), $src.Length, (Get-ResourceHash $src.FullName.ToLowerInvariant())
    $cache = Join-Path $env:LOCALAPPDATA "cyberwise\cache\resource-paths-$stamp.bin"
    if (-not (Test-Path -LiteralPath $cache)) {
        $dir = Split-Path -Parent $cache
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $in  = [IO.File]::OpenRead($IndexPath)
        $ds  = New-Object IO.Compression.DeflateStream($in, [IO.Compression.CompressionMode]::Decompress)
        $tmp = "$cache.$PID.tmp"
        $out = [IO.File]::Create($tmp)
        try { $ds.CopyTo($out) } finally { $out.Dispose(); $ds.Dispose(); $in.Dispose() }
        # Move into place only once complete: a half-written cache read by the
        # next run would resolve garbage rather than fail.
        Move-Item -LiteralPath $tmp -Destination $cache -Force
        Get-ChildItem -LiteralPath $dir -Filter 'resource-paths-*.bin' |
            Where-Object { $_.FullName -ne $cache } | Remove-Item -Force -ErrorAction SilentlyContinue
    }

    $bytes = [IO.File]::ReadAllBytes($cache)
    $magic = if ($bytes.Length -ge 5) { [Text.Encoding]::ASCII.GetString($bytes, 0, 5) } else { '' }
    if ($bytes.Length -lt 37 -or $magic -notin 'CWPX1', 'CWPX2') {
        Write-Warning "Resource-path index is not a CWPX1/CWPX2 file; ignoring it."
        return $null
    }

    $script:CWPX = [pscustomobject]@{
        Bytes     = $bytes
        # CWPX1 carries no shipped flag: every path in it reads as shipped,
        # which is exactly what the 2.31 table claimed, rightly or not.
        HasFlags  = ($magic -eq 'CWPX2')
        Count     = [BitConverter]::ToUInt32($bytes, 5)
        BlockSize = [BitConverter]::ToUInt32($bytes, 9)
        HashOff   = [BitConverter]::ToUInt32($bytes, 13)
        HashLen   = [BitConverter]::ToUInt32($bytes, 17)
        BlkOff    = [BitConverter]::ToUInt32($bytes, 21)
        BlkLen    = [BitConverter]::ToUInt32($bytes, 25)
        BodyOff   = [BitConverter]::ToUInt32($bytes, 29)
        BodyLen   = [BitConverter]::ToUInt32($bytes, 33)
    }
    return $script:CWPX
}

function Find-CwpxEntry {
    # The raw 32-bit ordinal word for a hash, or -1. Private: callers want a
    # path or a shipped flag, and both are derived from this one search.
    param($ix, [uint64] $Hash)

    # The table stores hashes SIGNED, because SQLite has no unsigned 64-bit
    # integer. Comparing a uint64 against those directly finds nothing for
    # every hash above 2^63 - which is half of them, silently.
    $signed = [BitConverter]::ToInt64([BitConverter]::GetBytes($Hash), 0)

    $lo = 0
    $hi = [int]($ix.HashLen / 12) - 1
    while ($lo -le $hi) {
        $mid = [int](($lo + $hi) / 2)
        $at  = $ix.HashOff + $mid * 12
        $probe = [BitConverter]::ToInt64($ix.Bytes, $at)
        if ($probe -eq $signed) { return [int64][BitConverter]::ToUInt32($ix.Bytes, $at + 8) }
        if ($probe -lt $signed) { $lo = $mid + 1 } else { $hi = $mid - 1 }
    }
    return [int64]-1
}

function Test-ResourceShipped {
    <#
    .SYNOPSIS
        Does the base game actually ship this file? $true, $false, or $null.
    .DESCRIPTION
        $true  - shipped in the game version the table describes.
        $false - a real CDPR path the game does NOT ship: cut content, a source
                 asset, or a file a patch removed. A mod that patches or links
                 to it is pointing at nothing.
        $null  - the table has never heard of the hash, which almost always
                 means it belongs to a mod.
        Use this, never a non-null Resolve-ResourceHash, to decide whether
        something is "in the base game".
    #>
    param(
        [Parameter(Mandatory, ValueFromPipeline)] [uint64] $Hash,
        [string] $IndexPath
    )
    begin { $ix = Get-ResourcePathIndex -IndexPath $IndexPath }
    process {
        if (-not $ix) { return $null }
        $word = Find-CwpxEntry $ix $Hash
        if ($word -lt 0) { return $null }
        if (-not $ix.HasFlags) { return $true }
        return (($word -band $script:CwpxUnshipped) -eq 0)
    }
}

function Resolve-ResourceHash {
    <#
    .SYNOPSIS
        The path for an archive hash, or $null when the table does not know it.
    .DESCRIPTION
        $null is a real answer and must not be dressed up as one: the table
        covers 99.89% of base-game and EP1 files, so an unresolved hash usually
        means the resource belongs to a MOD rather than to the game - which is
        itself information, and the opposite of "this file does not exist".

        A path back does NOT mean the game ships the file: 207,520 of the
        table's paths are cut or source assets. Ask Test-ResourceShipped.
    #>
    param(
        [Parameter(Mandatory, ValueFromPipeline)] [uint64] $Hash,
        [string] $IndexPath
    )
    begin { $ix = Get-ResourcePathIndex -IndexPath $IndexPath }
    process {
        if (-not $ix) { return $null }

        $word = Find-CwpxEntry $ix $Hash
        if ($word -lt 0) { return $null }
        $ordinal = $word -band $script:CwpxOrdinal

        # Front-coded body: seek the block, then walk forward, rebuilding each
        # path from the previous one's shared prefix.
        $block = [int]([math]::Floor($ordinal / $ix.BlockSize))
        $within = $ordinal - $block * $ix.BlockSize
        $p = $ix.BodyOff + [BitConverter]::ToUInt32($ix.Bytes, $ix.BlkOff + $block * 4)

        $len = [BitConverter]::ToUInt16($ix.Bytes, $p); $p += 2
        $cur = New-Object byte[] $len
        [Array]::Copy($ix.Bytes, $p, $cur, 0, $len); $p += $len

        for ($i = 1; $i -le $within; $i++) {
            $shared = $ix.Bytes[$p]; $p += 1
            $sufLen = [BitConverter]::ToUInt16($ix.Bytes, $p); $p += 2
            $next = New-Object byte[] ($shared + $sufLen)
            if ($shared -gt 0) { [Array]::Copy($cur, 0, $next, 0, $shared) }
            [Array]::Copy($ix.Bytes, $p, $next, $shared, $sufLen); $p += $sufLen
            $cur = $next
        }
        return [Text.Encoding]::UTF8.GetString($cur)
    }
}

function Resolve-ResourceHashes {
    <#
    .SYNOPSIS
        Bulk form: a hashtable of hash -> path for the hashes it knows.
    .DESCRIPTION
        A conflict scan asks about thousands of hashes at once, and the index
        loads once for the whole set rather than once per call.
    #>
    param(
        [Parameter(Mandatory)] [uint64[]] $Hashes,
        [string] $IndexPath
    )
    $map = @{}
    $ix = Get-ResourcePathIndex -IndexPath $IndexPath
    if (-not $ix) { return $map }
    foreach ($h in $Hashes) {
        $p = Resolve-ResourceHash -Hash $h -IndexPath $IndexPath
        if ($p) { $map[$h] = $p }
    }
    return $map
}

function Find-ResourcePath {
    <#
    .SYNOPSIS
        Every known path matching a wildcard, with its hash and whether it ships.
    .DESCRIPTION
        The reverse direction, and the one that makes quest work possible: you
        know the shape of what you are looking for (`*\sq026\*.questphase`) and
        need the hashes to look for inside mod archives.

        The body is stored in PATH order, so a prefix search could binary-search
        it - but a substring search cannot, and substring is what people
        actually have ("clouds", "sq026"). So this decodes the whole table once
        and caches the result for the session. It is one pass over ~760,000
        entries; the alternative is a second index nobody would keep in step.
    #>
    param(
        [Parameter(Mandatory)] [string] $Like,
        [string] $IndexPath
    )

    $ix = Get-ResourcePathIndex -IndexPath $IndexPath
    if (-not $ix) { return @() }

    if (-not $script:AllPaths) {
        $list = New-Object 'System.Collections.Generic.List[string]' ([int]$ix.Count)
        $p = [int]$ix.BodyOff
        $end = $p + [int]$ix.BodyLen
        $cur = $null
        $n = 0
        while ($p -lt $end) {
            if ($n % $ix.BlockSize -eq 0) {
                $len = [BitConverter]::ToUInt16($ix.Bytes, $p); $p += 2
                $cur = New-Object byte[] $len
                [Array]::Copy($ix.Bytes, $p, $cur, 0, $len); $p += $len
            } else {
                $shared = $ix.Bytes[$p]; $p += 1
                $sufLen = [BitConverter]::ToUInt16($ix.Bytes, $p); $p += 2
                $next = New-Object byte[] ($shared + $sufLen)
                if ($shared -gt 0) { [Array]::Copy($cur, 0, $next, 0, $shared) }
                [Array]::Copy($ix.Bytes, $p, $next, $shared, $sufLen); $p += $sufLen
                $cur = $next
            }
            $list.Add([Text.Encoding]::UTF8.GetString($cur))
            $n++
        }
        $script:AllPaths = $list
    }

    $out = New-Object 'System.Collections.Generic.List[object]'
    foreach ($p in $script:AllPaths) {
        if ($p -like $Like) {
            $h = Get-ResourceHash $p
            $word = Find-CwpxEntry $ix $h
            $ships = if (-not $ix.HasFlags) { $true } else { ($word -ge 0) -and (($word -band $script:CwpxUnshipped) -eq 0) }
            $out.Add([pscustomobject]@{ Path = $p; Hash = $h; Shipped = $ships })
        }
    }
    return $out
}
