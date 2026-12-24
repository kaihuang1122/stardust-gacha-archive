#requires -Version 5.1

[CmdletBinding()]
param()

# Genshin's API leaves item_id empty, so ids come from an offline name index.

. (Join-Path $PSScriptRoot "service-fixture.ps1")
$fixtureRoot = New-ServiceFixture -Name "item-id"
. (Join-Path $fixtureRoot "local\StarDustArchive.ps1")

function Get-GameRecordCount {
    param($Archive, [string]$Game)
    $count = 0
    foreach ($account in @($Archive.$Game)) { $count += @($account.list).Count }
    return $count
}

function Set-DictionaryResponse {
    # Stands in for the HTTP client, so no test needs the network.
    param([string]$Text, [int]$Status = 200)
    [void][Reflection.Assembly]::LoadWithPartialName("System.Net.Http")
    $script:DictionaryText = $Text
    $script:DictionaryStatus = $Status
}
function New-PrivateHttpClient {
    $client = New-Object psobject
    $client | Add-Member -MemberType ScriptMethod -Name GetAsync -Value {
        param($Url)
        $script:RequestedUrl = [string]$Url
        $message = New-Object Net.Http.HttpResponseMessage -ArgumentList ([Net.HttpStatusCode]$script:DictionaryStatus)
        $message.Content = New-Object Net.Http.StringContent -ArgumentList $script:DictionaryText
        return [Threading.Tasks.Task]::FromResult([Net.Http.HttpResponseMessage]$message)
    }
    $client | Add-Member -MemberType ScriptMethod -Name Dispose -Value { }
    return $client
}

try {
    $official = Get-Content -LiteralPath (Join-Path $PSScriptRoot "fixtures\hk4e-official-response-missing-item-id.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $legacy = Get-Content -LiteralPath (Join-Path $PSScriptRoot "fixtures\uigf-v4.2-empty-hk4e-item-id.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $expectedIds = @("10000089", "15304")
    $knownCharacterName = [string]$official.data.list[0].name
    $knownWeaponName = [string]$official.data.list[1].name
    $unknownName = [string]$legacy.hk4e[0].list[2].name

    # Characters whose absence broke a release: v1.1.0 lacked Alyosha, v1.1.1
    # lacked the other two. English aliases keep this file ASCII-safe.
    $pinned = [ordered]@{ "Alyosha" = "10000148"; "Vodyanitsa" = "10000140"; "Anastasya" = "10000149" }
    foreach ($name in $pinned.Keys) {
        Assert-Equal (Get-GenshinItemId -Name $name) $pinned[$name] "The bundled index is out of date for $name."
    }

    # --- Official responses ---------------------------------------------------
    for ($itemIndex = 0; $itemIndex -lt @($official.data.list).Count; $itemIndex++) {
        $item = $official.data.list[$itemIndex]
        Assert-True ($null -eq $item.PSObject.Properties["item_id"]) "The official-response fixture unexpectedly contains item_id."
        $record = Convert-ApiItemToRecord -Item $item -Game "hk4e" -PoolType "301"
        Assert-Equal $record.item_id $expectedIds[$itemIndex] "A missing Genshin item_id was not filled in."
        Assert-Equal $record.id $item.id "Conversion changed the record id."
        Assert-Equal $record.name $item.name "Conversion changed the item name."
    }
    $itemWithId = $official.data.list[0] | Select-Object *
    $itemWithId | Add-Member -NotePropertyName item_id -NotePropertyValue "99999999"
    Assert-Equal (Convert-ApiItemToRecord -Item $itemWithId -Game "hk4e" -PoolType "301").item_id "99999999" "An item_id from the official API was overwritten."

    # An item newer than the index is kept with its name and without an id.
    [void](Assert-PublicError -Code "unresolved_item_id" -Message "The resolver accepted an unknown name." -Action { Get-GenshinItemId -Name $unknownName })
    $unknownItem = $official.data.list[0] | Select-Object *
    $unknownItem.name = $unknownName
    $unknownRecord = Convert-ApiItemToRecord -Item $unknownItem -Game "hk4e" -PoolType "301"
    Assert-Equal $unknownRecord.name $unknownName "An unknown item lost its name."
    Assert-Equal $unknownRecord.item_id "" "An id was invented for an unknown item."

    # Only a Lightrace Wish keeps op_gacha_type; it is noise everywhere else.
    $item = $official.data.list[0] | Select-Object *
    $item.gacha_type = "500"
    $item | Add-Member -NotePropertyName op_gacha_type -NotePropertyValue "5001"
    Assert-Equal (Convert-ApiItemToRecord -Item $item -Game "hk4e" -PoolType "500").op_gacha_type "5001" "A Lightrace Wish cannot be told from a Chronicled Wish."
    $item.gacha_type = "400"
    $item.op_gacha_type = "301"
    $characterRecord = Convert-ApiItemToRecord -Item $item -Game "hk4e" -PoolType "301"
    Assert-Equal "$($characterRecord.gacha_type)/$($characterRecord.uigf_gacha_type)" "400/301" "The second character banner was stored wrongly."
    Assert-True ($null -eq $characterRecord.PSObject.Properties["op_gacha_type"]) "op_gacha_type was stored for an ordinary banner."

    # --- Records that hold nothing but ids --------------------------------------
    # UIGF allows this. Up to v1.1.1 such a file turned stored five-star pulls
    # into three-star "unknown items".
    function New-Document {
        param([string]$Game, [hashtable]$Fields)
        $record = [ordered]@{ id = "1736000000000020001"; time = "2026-08-01 12:00:00"; gacha_type = "301"; uigf_gacha_type = "301"; gacha_id = "2001" }
        foreach ($name in $Fields.Keys) { $record[$name] = $Fields[$name] }
        $document = New-EmptyArchive
        $document.$Game = @([pscustomobject]@{ uid = "100000001"; timezone = 8; lang = "zh-tw"; list = @([pscustomobject]$record) })
        return (ConvertTo-NormalizedArchive -Document $document)
    }
    foreach ($case in @(@("hk4e", "10000089", "5"), @("hk4e", "15304", "3"), @("hkrpg", "1001", "4"), @("nap", "1011", "3"))) {
        $record = (New-Document -Game $case[0] -Fields @{ item_id = $case[1] }).($case[0])[0].list[0]
        Assert-Equal $record.rank_type $case[2] "The rarity of $($case[0]) $($case[1]) was not looked up."
        Assert-True (($record.name -ne "") -and ($record.item_type -ne "")) "The name of $($case[0]) $($case[1]) was not looked up."
    }
    $placeholder = -join [char[]](0x672A, 0x77E5, 0x9805, 0x76EE) # "unknown item", as v1.1.1 stored it
    $healed = (New-Document -Game "hk4e" -Fields @{ item_id = "10000089"; name = $placeholder; item_type = "x"; rank_type = "3" }).hk4e[0].list[0]
    Assert-Equal "$($healed.name)/$($healed.rank_type)" "$knownCharacterName/5" "A record damaged by an older version was not healed."

    $complete = New-Document -Game "hk4e" -Fields @{ item_id = "99999999"; name = "Someone new"; item_type = "Character"; rank_type = "5"; op_gacha_type = "5001" }
    $before = $complete.hk4e[0].list[0] | ConvertTo-Json -Compress
    $idsOnly = New-Document -Game "hk4e" -Fields @{ item_id = "99999999" }
    Assert-Equal $idsOnly.hk4e[0].list[0].rank_type "" "A rarity was invented for an unknown item."
    $export = (Get-ExportDocument -Archive $idsOnly).hk4e[0].list[0]
    foreach ($name in @("name", "item_type", "rank_type")) {
        Assert-True ($null -eq $export.PSObject.Properties[$name]) "The export contains an empty $name."
    }
    foreach ($order in @(@($complete, $idsOnly), @($idsOnly, $complete))) {
        $kept = (Merge-UigfArchives -Base $order[0] -Incoming $order[1]).Archive.hk4e[0].list[0]
        foreach ($name in @("item_id", "name", "item_type", "rank_type", "op_gacha_type")) {
            Assert-Equal $kept.$name ($before | ConvertFrom-Json).$name "Merging a sparse file changed $name."
        }
        $idsOnly = New-Document -Game "hk4e" -Fields @{ item_id = "99999999" }
    }

    # --- Repairing a stored archive -------------------------------------------
    $beforeCounts = @{}
    foreach ($game in @("hk4e", "hkrpg", "nap")) { $beforeCounts[$game] = Get-GameRecordCount -Archive $legacy -Game $game }
    $beforeStarRail = $legacy.hkrpg | ConvertTo-Json -Depth 16 -Compress
    $beforeIds = @($legacy.hk4e | ForEach-Object { $_.list } | ForEach-Object { [string]$_.id } | Sort-Object) -join ","

    $repair = Repair-GenshinItemIds -Archive $legacy
    Assert-Equal $repair.Repaired 2 "The repair did not fix both known items."
    Assert-Equal $repair.Unresolved 1 "The repair did not report the unknown item."
    foreach ($game in @("hk4e", "hkrpg", "nap")) {
        Assert-Equal (Get-GameRecordCount -Archive $repair.Archive -Game $game) $beforeCounts[$game] "Repair changed the number of $game records."
    }
    Assert-Equal ($repair.Archive.hkrpg | ConvertTo-Json -Depth 16 -Compress) $beforeStarRail "Repair changed another game's records."
    $repairedItems = @($repair.Archive.hk4e | ForEach-Object { $_.list })
    Assert-Equal (@($repairedItems | ForEach-Object { [string]$_.id } | Sort-Object) -join ",") $beforeIds "Repair removed or replaced a record."
    Assert-Equal @($repairedItems | Where-Object name -eq $knownCharacterName)[0].item_id "10000089" "Repair did not resolve the known character."
    Assert-Equal @($repairedItems | Where-Object name -eq $knownWeaponName)[0].item_id "15304" "Repair did not resolve the known weapon."
    Assert-Equal @($repairedItems | Where-Object name -eq $unknownName)[0].item_id "" "Repair invented an id."
    Assert-Equal (Repair-GenshinItemIds -Archive $repair.Archive).Repaired 0 "A second repair was not idempotent."

    # --- Updating the index on request ----------------------------------------
    Save-Archive -Archive (ConvertTo-NormalizedArchive -Document $repair.Archive)
    $bundledCount = (Get-GenshinItemMap).Count

    # A broken download never replaces a working index.
    foreach ($case in @(@("not json", 200), @('{"cht":{"A":10000001}}', 200), @("{}", 503))) {
        Set-DictionaryResponse -Text $case[0] -Status $case[1]
        [void](Assert-PublicError -Code "item_metadata_update_failed" -Message "A bad index was accepted: $($case[0])" -Action { Update-GenshinItemMap })
        Assert-True (-not (Test-Path -LiteralPath $script:GenshinItemMapUpdatePath)) "A bad index was saved."
        Assert-Equal (Get-GenshinItemMap).Count $bundledCount "A bad index changed the working one."
    }

    $names = [ordered]@{ $unknownName = 10000777; "Alyosha" = 10009999; "Traveler" = 5; "Ambiguous" = 10000501 }
    for ($number = 0; $number -lt 320; $number++) { $names["Test item $number"] = 10001000 + $number }
    $dictionary = [ordered]@{ en = $names; ko = [ordered]@{ "Ambiguous" = 10000502; "Second language" = 10000777 } }
    Set-DictionaryResponse -Text ($dictionary | ConvertTo-Json -Depth 4)
    $update = Update-GenshinItemMap
    Assert-Equal $script:RequestedUrl "https://api.uigf.org/dict/genshin/all.json" "The index is not read from the fixed address."
    Assert-Equal $update.unresolved 0 "The stored record did not get its id after the update."
    Assert-Equal @((Read-Archive).hk4e | ForEach-Object { $_.list } | Where-Object name -eq $unknownName)[0].item_id "10000777" "The repaired id was not stored."
    Assert-Equal (Get-GenshinItemId -Name "Second language") "10000777" "Other languages were not read."
    Assert-Equal (Get-GenshinItemId -Name "Alyosha") "10000148" "The download overruled the reviewed index."
    foreach ($name in @("Ambiguous", "Traveler")) {
        [void](Assert-PublicError -Code "unresolved_item_id" -Message "An unusable entry was accepted: $name" -Action { Get-GenshinItemId -Name $name })
    }

    # The update survives a restart, and a damaged one is ignored.
    $script:GenshinItemMap = $null
    Assert-Equal (Get-GenshinItemId -Name $unknownName) "10000777" "The updated index was not loaded again."
    [IO.File]::WriteAllText($script:GenshinItemMapUpdatePath, "{")
    $script:GenshinItemMap = $null
    Assert-Equal (Get-GenshinItemMap).Count $bundledCount "A damaged update broke the bundled index."
} finally {
    Remove-ServiceFixture -Path $fixtureRoot
}

Write-Output "item ID regression: current characters, official responses, unknown items, Lightrace marks, archive repair, and index updates passed"
