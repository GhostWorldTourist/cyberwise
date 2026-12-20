# Get-NexusModStatus.ps1 -- is the file you have the file the author means you to have?
#
#     .\Get-NexusModStatus.ps1 -ModId 1727,4198               # what is current on Nexus
#     .\Get-NexusModStatus.ps1 -Mo2                            # every mod in the MO2 profile
#     .\Get-NexusModStatus.ps1 -Mo2 -Requirements              # ...and what each says it needs
#     .\Get-NexusModStatus.ps1 -Mo2 -SaveJson n.json           # keep the payload
#     .\Get-NexusModStatus.ps1 -Mo2 -FromJson n.json           # re-read it offline
#
# ---------------------------------------------------------------------------
# WHY THIS EXISTS
# ---------------------------------------------------------------------------
#
# "Install the latest version" sounds like one lookup. On Nexus it is three, and
# each of the obvious shortcuts installed the wrong file on a real rebuild:
#
#   1. A mod's `version` field is the author's headline, not a file. Files have
#      their own versions and CATEGORIES - MAIN, UPDATE, OPTIONAL, OLD_VERSION,
#      ARCHIVED - and the file somebody had installed was routinely OLD_VERSION
#      or ARCHIVED while the page looked current.
#   2. `file_updates` links an old file to its replacement - when the author
#      used the uploader's "update" flow. Follow it to the end, not one hop -
#      but only forward in time, and the replacement is the last LIVE file on
#      the chain: Quickhack Fixes' MAIN 1.3.6 links to a 1.3.7 the author later
#      ARCHIVED as "not something needed", so 1.3.6 is current.
#   3. Authors also just upload a NEW main file under a new name and archive the
#      old one, with no update link at all. Measured on the 2026-12-07 rebuild:
#      Load Begone 2.1.1a was ARCHIVED (current: 3.4.0), Ripperdoc 1.6 was
#      OLD_VERSION (current: 1.8.1-fix1). Only comparing against the CURRENT
#      MAIN files catches that, so an installed file that is no longer MAIN is
#      reported with the MAIN files that replaced it.
#
# Under MO2 the installed file id comes from each mod's meta.ini, which is the
# record MO2 itself keeps - and a meta.ini whose id line is corrupt is named,
# because MO2's own update check is silently blind for that mod.
#
# -Requirements asks Nexus's GraphQL API what each mod page declares it needs
# and checks every requirement against the mod ids installed in the profile. A
# declared requirement with no installed mod is a finding; whether it truly
# matters is the reader's call - some pages list optional "requirements".
#
# THE KEY: -NexusApiKey, else $env:NEXUS_API_KEY, else Credential Manager via
# NexusCredential.ps1. It is never printed, and never written into -SaveJson.

[CmdletBinding()]
param(
    [int[]]  $ModId,

    [switch] $Mo2,
    [string] $Mo2Instance,
    [string] $Mo2Profile,

    [switch] $Requirements,

    [string] $NexusApiKey,
    [string] $FromJson,
    [string] $SaveJson,
    [switch] $Json,
    [string] $Game = 'cyberpunk2077'
)

# --- upstream guard ---------------------------------------------------------
# Advisory, and only that: silent while this copy matches what shipped, one
# short line when it does not, and it never blocks or changes an exit code.
# Rationale, and why it is deliberately not a PreToolUse hook: UpstreamGuard.ps1.
$cwGuard = Join-Path $PSScriptRoot '..\..\cyberwise\tools\UpstreamGuard.ps1'
if (Test-Path -LiteralPath $cwGuard) { try { . $cwGuard; Invoke-CwStartupGuard } catch { } }


$ErrorActionPreference = 'Stop'

# --- what is installed --------------------------------------------------------
# One row per thing to check: a display name, a mod id, and - when known - the
# file id that is installed.
$installed = @()
if ($Mo2 -or $Mo2Instance) {
    . (Join-Path $PSScriptRoot '..\..\cyberwise\tools\Mo2Instance.ps1')
    $mo = Find-Mo2Instance -Path $Mo2Instance -Profile $Mo2Profile
    foreach ($m in Get-Mo2ModList -Instance $mo | Where-Object { $_.Enabled -and -not $_.Separator -and -not $_.Unmanaged }) {
        $meta = Get-Mo2ModMeta -Instance $mo -Mod $m.Name
        $installed += [pscustomobject]@{
            Name    = $m.Name
            ModId   = if ($meta) { $meta.ModId } else { $null }
            FileId  = if ($meta) { $meta.FileId } else { $null }
            Corrupt = [bool]($meta -and $meta.Corrupt)
        }
    }
}
foreach ($id in @($ModId)) {
    if ($id -and -not ($installed | Where-Object { $_.ModId -eq $id })) {
        $installed += [pscustomobject]@{ Name = $null; ModId = $id; FileId = $null; Corrupt = $false }
    }
}
if (-not $installed.Count) { throw 'nothing to check: pass -ModId, or -Mo2 for an MO2 profile' }
$ids = @($installed | Where-Object { $_.ModId -gt 0 } | ForEach-Object ModId | Sort-Object -Unique)

# --- fetch, or read a saved payload --------------------------------------------
if ($FromJson) {
    $payload = [IO.File]::ReadAllText($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($FromJson)) | ConvertFrom-Json
} else {
    # A key on the command line is visible to every process on the machine; the
    # environment is strictly better. See Compare-Collection.ps1.
    if (-not $NexusApiKey -and $env:NEXUS_API_KEY) { $NexusApiKey = $env:NEXUS_API_KEY }
    if (-not $NexusApiKey) {
        $cred = Join-Path $PSScriptRoot '..\..\cyberwise-reports\tools\NexusCredential.ps1'
        if (Test-Path -LiteralPath $cred) { . $cred; $NexusApiKey = Get-NexusApiKey -ErrorAction SilentlyContinue }
    }
    if (-not $NexusApiKey) { throw 'No Nexus API key. Set NEXUS_API_KEY, pass -NexusApiKey, store one with NexusCredential.ps1, or re-read a saved payload with -FromJson.' }
    $headers = @{ apikey = $NexusApiKey; 'Application-Name' = 'cyberwise'; 'Application-Version' = '1.0' }

    $mods = [ordered]@{}
    foreach ($id in $ids) {
        $entry = [ordered]@{ mod = $null; files = $null; error = $null }
        try {
            $entry.mod   = Invoke-RestMethod -Uri "https://api.nexusmods.com/v1/games/$Game/mods/$id.json" -Headers $headers -TimeoutSec 30
            $entry.files = Invoke-RestMethod -Uri "https://api.nexusmods.com/v1/games/$Game/mods/$id/files.json" -Headers $headers -TimeoutSec 30
        } catch {
            # A removed or hidden page 404s; that is a finding, not a crash.
            $entry.error = $_.Exception.Message
        }
        $mods["$id"] = $entry
        Start-Sleep -Milliseconds 150
    }

    $reqs = [ordered]@{}
    if ($Requirements -and $ids.Count) {
        # GraphQL takes a batch; no key needed for public pages.
        for ($i = 0; $i -lt $ids.Count; $i += 50) {
            $chunk = @($ids[$i..([Math]::Min($i + 49, $ids.Count - 1))])
            $q = 'query($ids:[CompositeDomainWithIdInput!]!){ legacyModsByDomain(ids:$ids){ nodes{ modId name modRequirements{ nexusRequirements{ nodes{ modId modName notes } } } } } }'
            $vars = @{ ids = @($chunk | ForEach-Object { @{ gameDomain = $Game; modId = $_ } }) }
            $body = @{ query = $q; variables = $vars } | ConvertTo-Json -Depth 8
            $r = Invoke-RestMethod -Uri 'https://api.nexusmods.com/v2/graphql' -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 60
            foreach ($n in @($r.data.legacyModsByDomain.nodes)) {
                $reqs["$($n.modId)"] = @($n.modRequirements.nexusRequirements.nodes | ForEach-Object {
                    [ordered]@{ modId = $_.modId; modName = $_.modName; notes = $_.notes }
                })
            }
        }
    }
    $payload = [pscustomobject]@{ game = $Game; fetchedAt = (Get-Date).ToString('s'); mods = $mods; requirements = $reqs }
    if ($SaveJson) {
        $out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($SaveJson)
        [IO.File]::WriteAllText($out, ($payload | ConvertTo-Json -Depth 12), (New-Object Text.UTF8Encoding $false))
    }
    $payload = ($payload | ConvertTo-Json -Depth 12) | ConvertFrom-Json   # one shape for both routes
}

# --- judge each installed file -------------------------------------------------------
function Get-Prop($o, [string] $n) { if ($null -eq $o) { return $null }; $p = $o.PSObject.Properties[$n]; if ($p) { $p.Value } else { $null } }

$installedIds = @($installed | Where-Object { $_.ModId -gt 0 } | ForEach-Object ModId)
$rows = foreach ($it in $installed) {
    $state = $null; $detail = $null; $have = $null; $latest = @()
    $e = if ($it.ModId -gt 0) { Get-Prop $payload.mods "$($it.ModId)" } else { $null }
    $page = Get-Prop $e 'mod'
    $files = @(Get-Prop (Get-Prop $e 'files') 'files')
    $updates = @(Get-Prop (Get-Prop $e 'files') 'file_updates')
    $main = @($files | Where-Object { $_.category_name -eq 'MAIN' } | Sort-Object uploaded_timestamp -Descending)
    $latest = @($main | ForEach-Object { "$($_.name) $($_.version) (#$($_.file_id))" })

    if (-not $it.ModId) { $state = 'no-id'; $detail = 'no Nexus mod id recorded - installed from a local file, or by hand' }
    elseif (Get-Prop $e 'error') { $state = 'unavailable'; $detail = "the mod page could not be read: $(Get-Prop $e 'error')" }
    elseif ($page -and $page.status -and $page.status -ne 'published') { $state = 'unavailable'; $detail = "the page is '$($page.status)'" }
    elseif ($it.Corrupt) { $state = 'unknown'; $detail = "meta.ini's file id line is corrupt (a control character), so MO2 cannot check this mod for updates either" }
    elseif (-not $it.FileId) { $state = 'unknown'; $detail = 'no installed file id recorded' }
    else {
        $f = $files | Where-Object { $_.file_id -eq $it.FileId } | Select-Object -First 1
        $have = if ($f) { "$($f.name) $($f.version)" } else { "#$($it.FileId)" }
        # Follow the update chain to its END - a file can be updated many times -
        # but ONLY FORWARD IN TIME. Authors re-link files by hand, and the links
        # are not checked by Nexus: on Weapon Conditioning the current MAIN
        # 1.4.4 links to 1.4.2, which links to 1.4.3, so a blind walk "updated"
        # 1.4.4 to 1.4.3. A hop counts only when the target file exists and
        # was uploaded after the file it replaces.
        $upAt = @{}; foreach ($x in $files) { $upAt[[long]$x.file_id] = [long]$x.uploaded_timestamp }
        $catOf = @{}; foreach ($x in $files) { $catOf[[long]$x.file_id] = $x.category_name }
        $live = 'MAIN', 'UPDATE', 'OPTIONAL', 'MISCELLANEOUS'
        $cur = [long]$it.FileId; $path = @($cur)
        while ($path.Count -le 50) {
            $next = $updates | Where-Object {
                [long]$_.old_file_id -eq $cur -and $upAt.ContainsKey([long]$_.new_file_id) -and $upAt[[long]$_.new_file_id] -gt $upAt[$cur]
            } | Sort-Object { $upAt[[long]$_.new_file_id] } -Descending | Select-Object -First 1
            if (-not $next) { break }
            $cur = [long]$next.new_file_id; $path += $cur
        }
        # The chain's replacement is the LAST LIVE file on it, not its end. A link
        # can point at a file the author later archived or retired (Quickhack Fixes
        # 1.3.6 MAIN -> 1.3.7 ARCHIVED, "not something needed"): the link is real and
        # forward in time, but its target is withdrawn, so it replaces nothing.
        # Old versions in the MIDDLE of a chain are fine to pass through.
        $hops = 0
        for ($i = $path.Count - 1; $i -gt 0; $i--) { if ($catOf[$path[$i]] -in $live) { $hops = $i; break } }
        $cur = $path[$hops]
        $end = $files | Where-Object { $_.file_id -eq $cur } | Select-Object -First 1
        if (-not $f) {
            $state = 'gone'; $detail = 'the installed file is no longer listed on the page at all'
        } elseif ($hops -gt 0 -and $end) {
            $state = 'superseded'; $detail = "replaced by $($end.name) $($end.version) (#$($end.file_id)) via the update chain"
        } elseif ($f.category_name -in $live) {
            # UPDATE is a live category - a patch file meant to sit on a main
            # one - not a sign of age.
            $state = 'current'
        } else {
            # Trap 3: archived with no update link. The current MAIN files are
            # the only evidence of what replaced it.
            $state = 'superseded'
            $detail = "the installed file is $($f.category_name), with no update link; current MAIN: $(if ($latest) { $latest -join '; ' } else { 'none' })"
        }
    }

    $needs = @()
    $reqList = Get-Prop $payload.requirements "$($it.ModId)"
    foreach ($r in @($reqList)) {
        if (-not $r -or -not $r.modId) { continue }
        $needs += [pscustomobject]@{ ModId = [int]$r.modId; Name = $r.modName; Installed = ($installedIds -contains [int]$r.modId) }
    }

    [pscustomobject]@{
        Mod        = if ($it.Name) { $it.Name } elseif ($page) { $page.name } else { "#$($it.ModId)" }
        ModId      = $it.ModId
        Installed  = $have
        State      = $state
        Detail     = $detail
        LatestMain = $latest
        Requires   = $needs
    }
}
$rows = @($rows)

if ($Json) { $rows | ConvertTo-Json -Depth 5; exit 0 }

$order = @{ superseded = 0; gone = 1; unavailable = 2; unknown = 3; 'no-id' = 4; current = 5 }
$counts = $rows | Group-Object State | ForEach-Object { "$($_.Count) $($_.Name)" }
Write-Host ("Nexus status for {0} mod(s): {1}" -f $rows.Count, ($counts -join ', ')) -ForegroundColor Cyan
foreach ($r in ($rows | Where-Object { $_.State -ne 'current' -and $_.State -ne 'no-id' } | Sort-Object { $order[$_.State] }, Mod)) {
    $c = if ($r.State -eq 'superseded' -or $r.State -eq 'gone') { 'Yellow' } else { 'DarkYellow' }
    Write-Host ("  {0,-11} {1}{2}" -f $r.State.ToUpper(), $r.Mod, $(if ($r.Installed) { "  [$($r.Installed)]" })) -ForegroundColor $c
    if ($r.Detail) { Write-Host "              $($r.Detail)" -ForegroundColor DarkGray }
}
$noId = @($rows | Where-Object State -eq 'no-id')
if ($noId.Count) { Write-Host ("  {0} mod(s) have no Nexus id and were not checked: {1}" -f $noId.Count, (($noId | Select-Object -First 8 | ForEach-Object Mod) -join ', ') + $(if ($noId.Count -gt 8) { ', ...' })) -ForegroundColor DarkGray }

if ($Requirements) {
    $missing = @(foreach ($r in $rows) { foreach ($n in $r.Requires | Where-Object { -not $_.Installed }) { [pscustomobject]@{ Mod = $r.Mod; Needs = "$($n.Name) (#$($n.ModId))" } } })
    Write-Host ''
    if ($missing.Count) {
        Write-Host "declared requirements with no installed mod ($($missing.Count)):" -ForegroundColor Cyan
        foreach ($g in ($missing | Group-Object Needs | Sort-Object Count -Descending)) {
            Write-Host ("  {0}  <- {1}" -f $g.Name, (($g.Group | ForEach-Object Mod) -join ', '))
        }
        Write-Host '  A page''s requirements list is author-written: some entries are optional or already covered by another mod. Read before installing.' -ForegroundColor DarkGray
    } else {
        Write-Host 'every declared requirement is installed.' -ForegroundColor Green
    }
}
exit 0
