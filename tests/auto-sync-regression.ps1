#requires -Version 5.1

[CmdletBinding()]
param()

# Runs the real sync code against a scripted stand-in for the official API.

. (Join-Path $PSScriptRoot "service-fixture.ps1")
$fixtureRoot = New-ServiceFixture -Name "auto-sync"
. (Join-Path $fixtureRoot "local\StarDustArchive.ps1")

$apiHosts = @{
    hk4e = "https://public-operation-hk4e-sg.hoyoverse.com/gacha_info/api/getGachaLog"
    hkrpg = "https://public-operation-hkrpg-sg.hoyoverse.com/common/hkrpg_gacha_record/api/getGachaLog"
    nap = "https://public-operation-nap-sg.hoyoverse.com/common/gacha_record/api/getGachaLog"
}
$regions = @{ hk4e = "os_cht"; hkrpg = "prod_official_cht"; nap = "prod_gf_sg" }

# $script:Links: authkey -> @{ Pools = @{ type = records, newest first }; Expired; FailPool; FailPage; Grouped; ShortCodeOnly; Announced }
$script:Links = @{}
$script:Discovered = @{}
$script:Requests = New-Object System.Collections.ArrayList
$script:CancelAfter = 0

function Wait-SyncDelay {
    param([int]$Milliseconds)
    Assert-SyncClientConnected
}

function Assert-SyncClientConnected {
    if (($script:CancelAfter -gt 0) -and ($script:Requests.Count -ge $script:CancelAfter)) {
        Throw-PublicError -Status 499 -Code "sync_cancelled" -Message "cancelled"
    }
}

function Invoke-GachaPage {
    param($Client, [Uri]$Uri, [switch]$OptionalPool, [switch]$Once)

    $query = ConvertFrom-QueryString -Query $Uri.Query
    $link = $script:Links[[string]$query["authkey"]]
    if ($link["Expired"]) { Throw-PublicError -Status 401 -Code "gacha_url_expired" -Message "expired" }
    if ($Uri.AbsolutePath -eq "/gacha_info/api/getConfigList") {
        return [pscustomobject]@{ gacha_type_list = @($link["Announced"] | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ key = $_ } }) }
    }

    $type = [string]$query["gacha_type"]
    if ($query.ContainsKey("real_gacha_type")) { $type = [string]$query["real_gacha_type"] }
    [void]$script:Requests.Add([pscustomobject]@{ Key = [string]$query["authkey"]; Type = $type; EndId = [string]$query["end_id"]; Query = $query; Path = $Uri.AbsolutePath })
    if ($link["ShortCodeOnly"] -and $query.ContainsKey("gacha_type")) { return [pscustomobject]@{ list = @() } }

    $all = @($link["Pools"][$type] | Where-Object { $_ })
    $start = 0
    if ($query["end_id"] -ne "0") {
        while (($start -lt $all.Count) -and ($all[$start].id -ne $query["end_id"])) { $start++ }
        $start++
    }
    if (($link["FailPool"] -eq $type) -and ($start -ge 20)) {
        Throw-PublicError -Status 502 -Code "upstream_unreachable" -Message "simulated outage"
    }
    $rows = @($all | Select-Object -Skip $start -First 20)
    $data = [ordered]@{ region_time_zone = 8; list = $rows }
    if ($link["Grouped"]) {
        # Star Rail 3.5 and later: a ten-pull is one entry with an item_group.
        $data["list"] = @()
        $data["list_v2"] = @($rows | Select-Object -First 1) + @([pscustomobject]@{ item_group = @($rows | Select-Object -Skip 1) })
    }
    return [pscustomobject]$data
}

function Find-GachaUrlCandidates {
    param($Game, $DiagnosticId)
    $script:ScannedGames += $Game
    $entry = $script:Discovered[$Game]
    if ($entry -is [string]) { throw $entry }
    if ($null -eq $entry) { return [pscustomobject]@{ Candidates = @(); GameSeen = $false } }
    return [pscustomobject]@{ Candidates = @($entry); GameSeen = $true }
}

function New-Rows {
    param([string]$Uid, [string]$Type, [int]$Count, [string]$Game = "hk4e", [int]$FirstId = 1, [string]$Name = "")
    if (-not $Name) { $Name = if ($Game -eq "hk4e") { "Alyosha" } else { "Test item" } }
    $rows = for ($index = $Count - 1; $index -ge 0; $index--) {
        $row = [ordered]@{
            uid = $Uid
            gacha_type = $Type
            item_id = if ($Game -eq "hk4e") { "" } else { "1001" }
            count = "1"
            time = [DateTime]::new(2026, 12, 1).AddMinutes($FirstId + $index).ToString("yyyy-MM-dd HH:mm:ss")
            name = $Name
            item_type = "Character"
            rank_type = "4"
            id = "17900000000000{0:d5}" -f ($FirstId + $index)
        }
        if ($Game -ne "hk4e") { $row["gacha_id"] = "2001" }
        [pscustomobject]$row
    }
    return @($rows)
}

function New-Link {
    param([string]$Key, [string]$Game = "hk4e", [double]$HoursAgo = 1, [hashtable]$Server)
    $script:Links[$Key] = $Server
    $url = "$($apiHosts[$Game])?authkey=$Key&authkey_ver=1&sign_type=2&auth_appid=webview_gacha&game_biz=$($Game)_global&lang=zh-tw&region=$($regions[$Game])"
    return [pscustomobject]@{
        Captured = Resolve-CapturedGachaUrl -Url $url -RequestedGame $Game
        ObservedAt = [DateTime]::UtcNow.AddHours(-$HoursAgo)
        TimeKnown = $true
        SourceKind = "web_cache"
        FileRole = "data_2"
    }
}

function Invoke-TestSync {
    param([hashtable]$Body = @{ game = "hk4e" }, $Base = (New-EmptyArchive))
    $script:ScannedGames = @()
    $script:Requests.Clear()
    return Invoke-ArchiveSync -Body ([pscustomobject]$Body) -BaseArchive $Base -DiagnosticId "test"
}

function Get-StoredIds {
    param($Archive, [string]$Game = "hk4e", [string]$Uid, [string]$Type)
    $account = @($Archive.$Game | Where-Object { $_.uid -eq $Uid })
    if ($account.Count -eq 0) { return @() }
    return @($account[0].list | Where-Object { (-not $Type) -or ($_.gacha_type -eq $Type) } | ForEach-Object { $_.id })
}

try {
    # A first sync reads every page of every pool, in order, for one game only.
    $script:Discovered = @{ hk4e = New-Link -Key "first" -Server @{ Announced = @("200", "301", "600"); Pools = @{
        "301" = @(New-Rows -Uid "1" -Type "301" -Count 50) + @()
        "302" = New-Rows -Uid "1" -Type "302" -Count 20 -FirstId 100
        "600" = New-Rows -Uid "1" -Type "600" -Count 3 -FirstId 200
    } } }
    $first = Invoke-TestSync
    Assert-Equal ($script:ScannedGames -join ",") "hk4e" "A targeted sync scanned other games."
    Assert-Equal $first.Results[0].status "synced" "The first sync did not succeed."
    Assert-Equal $first.Results[0].added 73 "The first sync did not read every record."
    $storedIds = Get-StoredIds -Archive $first.Archive -Uid "1"
    Assert-Equal @($storedIds | Select-Object -Unique).Count 73 "Records were lost or duplicated."
    Assert-Equal ($storedIds -join ",") (@($storedIds | Sort-Object) -join ",") "Stored records are not in time order."
    Assert-Equal @(Get-StoredIds -Archive $first.Archive -Uid "1" -Type "600").Count 3 "A pool that only the official page knows about was not read."
    Assert-Equal $first.Archive.hk4e[0].timezone 8 "The time zone was not stored."
    Assert-Equal $first.Archive.hk4e[0].list[0].item_id "10000148" "A missing Genshin item_id was not filled in."

    # The next sync stops at the first page that is stored already.
    $script:Discovered.hk4e = New-Link -Key "again" -Server @{ Pools = @{ "301" = New-Rows -Uid "1" -Type "301" -Count 55 } }
    $second = Invoke-TestSync -Base $first.Archive
    Assert-Equal $second.Results[0].added 5 "An incremental sync added the wrong records."
    Assert-Equal @($script:Requests | Where-Object { $_.Type -eq "301" }).Count 2 "An incremental sync did not stop at known records."

    # A gap below known records needs a full scan.
    $hidden = @(5..9 | ForEach-Object { "17900000000000{0:d5}" -f $_ })
    $gapped = New-EmptyArchive
    $gapped.hk4e = @([pscustomobject]@{ uid = "1"; timezone = 8; lang = "zh-tw"; list = @($second.Archive.hk4e[0].list | Where-Object { $_.id -notin $hidden }) })
    Assert-Equal @($gapped.hk4e[0].list).Count 73 "The gap fixture is wrong."
    Assert-Equal (Invoke-TestSync -Base $gapped).Results[0].added 0 "The gap fixture is not hidden behind known records."
    Assert-Equal (Invoke-TestSync -Base $gapped -Body @{ game = "hk4e"; full = $true }).Results[0].added 5 "A full scan did not fill the gap."

    # An expired link falls through to the next one, and a second account that
    # was opened within the last 24 hours is read as well. Older links are not.
    $script:Discovered.hk4e = @(
        (New-Link -Key "expired" -HoursAgo 0 -Server @{ Expired = $true }),
        (New-Link -Key "main" -HoursAgo 1 -Server @{ Pools = @{ "301" = New-Rows -Uid "1" -Type "301" -Count 5 } }),
        (New-Link -Key "main-older" -HoursAgo 2 -Server @{ Pools = @{ "301" = New-Rows -Uid "1" -Type "301" -Count 5 } }),
        (New-Link -Key "other" -HoursAgo 3 -Server @{ Pools = @{ "301" = New-Rows -Uid "2" -Type "301" -Count 4 } }),
        (New-Link -Key "yesterday" -HoursAgo 30 -Server @{ Pools = @{ "301" = New-Rows -Uid "3" -Type "301" -Count 4 } })
    )
    $several = Invoke-TestSync
    Assert-Equal $several.Results[0].status "synced" "An expired link stopped the sync."
    Assert-Equal $several.Results[0].accounts 2 "The second account was not found."
    Assert-Equal $several.Results[0].added 9 "Two accounts were not merged."
    Assert-Equal @($script:Requests | Where-Object { $_.Key -eq "yesterday" }).Count 0 "A link past its lifetime was still requested."
    Assert-Equal (@($script:Requests | Where-Object { $_.Key -eq "main-older" } | ForEach-Object { $_.Type }) -join ",") "100,200,301" "A second link of a finished account was read past the first record."

    # When a pool breaks off, finished pools are kept and the broken one is
    # dropped whole: keeping its newest page would hide the rest for good.
    $partialPools = @{
        "301" = New-Rows -Uid "1" -Type "301" -Count 30
        "302" = New-Rows -Uid "1" -Type "302" -Count 45 -FirstId 100
    }
    $script:Discovered.hk4e = New-Link -Key "breaks" -Server @{ FailPool = "302"; Pools = $partialPools }
    $partial = Invoke-TestSync
    Assert-Equal $partial.Results[0].status "partial" "A broken pool was not reported."
    Assert-Equal $partial.Results[0].error.code "upstream_unreachable" "The reason for a partial sync was lost."
    Assert-Equal @(Get-StoredIds -Archive $partial.Archive -Uid "1" -Type "301").Count 30 "A finished pool was thrown away."
    Assert-Equal @(Get-StoredIds -Archive $partial.Archive -Uid "1" -Type "302").Count 0 "Half a pool was stored."
    $script:Discovered.hk4e = New-Link -Key "recovers" -Server @{ Pools = $partialPools }
    Assert-Equal (Invoke-TestSync -Base $partial.Archive).Results[0].added 45 "The next sync did not complete the broken pool."

    # An item that is newer than the bundled index must not stop anything.
    $script:Discovered.hk4e = New-Link -Key "new-item" -Server @{ Pools = @{ "301" = New-Rows -Uid "1" -Type "301" -Count 2 -Name "Someone from the next version" } }
    $unknown = Invoke-TestSync
    Assert-Equal $unknown.Results[0].status "synced" "An unknown item stopped the sync."
    Assert-Equal $unknown.Results[0].unresolved 2 "Unknown items were not counted."
    Assert-Equal $unknown.Archive.hk4e[0].list[0].name "Someone from the next version" "An unknown item lost its name."

    # Cancelling never leaves a half-finished result behind.
    $script:Discovered.hk4e = New-Link -Key "cancel" -Server @{ Pools = $partialPools }
    $script:CancelAfter = 4
    [void](Assert-PublicError -Code "sync_cancelled" -Message "A cancelled sync did not stop." -Action { Invoke-TestSync })
    $script:CancelAfter = 0

    # Failures name the actual reason.
    $script:Discovered.hk4e = New-Link -Key "old" -HoursAgo 300 -Server @{ Expired = $true }
    $expired = Assert-PublicError -Code "gacha_url_expired" -Message "Expired links were not reported." -Action { Invoke-TestSync }
    Assert-True ($expired.Message.Contains([DateTime]::Now.AddHours(-300).ToString("yyyy/MM/dd"))) "The message does not say when the link was opened."
    $script:Discovered.hk4e = New-Link -Key "down" -Server @{ FailPool = "301"; Pools = @{ "301" = New-Rows -Uid "1" -Type "301" -Count 25 } }
    [void](Assert-PublicError -Code "upstream_unreachable" -Message "An outage in the first pool was hidden." -Action { Invoke-TestSync })
    $script:Discovered.hk4e = $null
    [void](Assert-PublicError -Code "game_not_found" -Message "A missing game was not reported." -Action { Invoke-TestSync })
    $script:Discovered.hk4e = @()
    [void](Assert-PublicError -Code "gacha_url_not_found" -Message "A game without a link was not reported." -Action { Invoke-TestSync })
    $script:Discovered.hk4e = "simulated crash"
    [void](Assert-PublicError -Code "discovery_failed" -Message "A crash while searching looked like a missing link." -Action { Invoke-TestSync })
    $url = "$($apiHosts.hk4e)?authkey=manual&authkey_ver=1&sign_type=2&auth_appid=webview_gacha&game_biz=hk4e_global&lang=zh-tw&region=os_cht"
    $script:Links["manual"] = @{ Expired = $true }
    [void](Assert-PublicError -Code "gacha_url_expired" -Message "An expired pasted link was not reported." -Action { Invoke-TestSync -Body @{ game = "hk4e"; url = $url } })
    Assert-Equal @($script:ScannedGames).Count 0 "A pasted link still scanned the computer."

    # Scanning all games isolates each one.
    $script:Discovered = @{
        hk4e = "simulated crash"
        hkrpg = New-Link -Key "rail" -Game "hkrpg" -Server @{ Grouped = $true; Pools = @{
            "11" = New-Rows -Uid "8" -Type "11" -Count 45 -Game "hkrpg"
            "21" = New-Rows -Uid "8" -Type "21" -Count 3 -Game "hkrpg" -FirstId 100
        } }
        nap = New-Link -Key "zone" -Game "nap" -Server @{ Pools = @{
            "2" = New-Rows -Uid "9" -Type "2001" -Count 25 -Game "nap"
            "102" = New-Rows -Uid "9" -Type "102" -Count 2 -Game "nap" -FirstId 100
        } }
    }
    $all = Invoke-TestSync -Body @{}
    $status = @{}
    foreach ($result in $all.Results) { $status[$result.game] = $result }
    Assert-Equal $status.hk4e.status "scan_failed" "A crash in one game was not reported."
    Assert-Equal $status.hkrpg.added 48 "Star Rail's grouped list was not read completely."
    Assert-Equal $status.nap.added 27 "ZZZ was not read completely."
    Assert-Equal @(Get-StoredIds -Archive $all.Archive -Game "nap" -Uid "9" -Type "2").Count 25 "A ZZZ alias was stored instead of the pool code."
    Assert-Equal @(Get-StoredIds -Archive $all.Archive -Game "nap" -Uid "9" -Type "102").Count 2 "The ZZZ rerun pool was not read."
    $napRequest = @($script:Requests | Where-Object { $_.Key -eq "zone" -and $_.Type -eq "102" })[0]
    Assert-Equal $napRequest.Query["gacha_type"] "12001" "ZZZ requests do not send the alias the history page sends."
    $collab = @($script:Requests | Where-Object { $_.Key -eq "rail" -and $_.Type -eq "21" })[0]
    Assert-True ($collab.Path.EndsWith("/getLdGachaLog")) "Star Rail collaboration pools use the wrong endpoint."

    # Older ZZZ servers answer only when the alias is left out.
    $script:Discovered = @{ nap = New-Link -Key "short" -Game "nap" -Server @{ ShortCodeOnly = $true; Pools = @{ "1" = New-Rows -Uid "9" -Type "1" -Count 22 -Game "nap" } } }
    Assert-Equal (Invoke-TestSync -Body @{ game = "nap" }).Results[0].added 22 "The short-code fallback for ZZZ does not work."
} finally {
    Remove-ServiceFixture -Path $fixtureRoot
}

Write-Output "auto sync regression: paging, incremental and full scans, announced pools, several links and accounts, partial results, unknown items, cancel, and every failure message passed"
