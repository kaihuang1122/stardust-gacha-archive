#requires -Version 5.1

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$sourcePath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\local\StarDustArchive.ps1"))
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw "StarDustArchive.ps1 has PowerShell parse errors." }

$requiredFunctions = @(
    "Throw-PublicError",
    "Get-PublicErrorInfo",
    "Get-ObjectValue",
    "ConvertTo-GenshinNameKey",
    "Get-GenshinItemMap",
    "ConvertTo-StandardRecord",
    "Get-GenshinItemId",
    "Set-RecordItemId",
    "Repair-GenshinItemIds",
    "Assert-ArchiveExportable",
    "Convert-ApiItemToRecord"
)
$definitions = @($ast.FindAll({
    param($node)
    return $node -is [Management.Automation.Language.FunctionDefinitionAst]
}, $true))
foreach ($functionName in $requiredFunctions) {
    $definition = $definitions | Where-Object { $_.Name -eq $functionName } | Select-Object -First 1
    if ($null -eq $definition) { throw "Missing function under test: $functionName" }
    Invoke-Expression $definition.Extent.Text
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-PublicError {
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Action,
        [Parameter(Mandatory = $true)][string]$Code,
        [int]$Status = 0,
        [Parameter(Mandatory = $true)][string]$Message
    )

    $actual = $null
    try {
        & $Action
    } catch {
        $actual = Get-PublicErrorInfo -ErrorRecord $_
    }
    if ($null -eq $actual) { throw $Message }
    Assert-True ($actual.Code -eq $Code) "$Message (expected code $Code, got $($actual.Code))"
    if ($Status -gt 0) {
        Assert-True ($actual.Status -eq $Status) "$Message (expected status $Status, got $($actual.Status))"
    }
}

function Get-GameRecordCount {
    param($Archive, [string]$Game)
    $count = 0
    foreach ($account in @($Archive.$Game)) { $count += @($account.list).Count }
    return $count
}

$officialFixturePath = Join-Path $PSScriptRoot "fixtures\hk4e-official-response-missing-item-id.json"
$legacyFixturePath = Join-Path $PSScriptRoot "fixtures\uigf-v4.2-empty-hk4e-item-id.json"
$script:GenshinItemMapPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\local\metadata\genshin-item-map.json"))
$script:GenshinItemMap = $null
$official = Get-Content -LiteralPath $officialFixturePath -Raw -Encoding UTF8 | ConvertFrom-Json
$legacy = Get-Content -LiteralPath $legacyFixturePath -Raw -Encoding UTF8 | ConvertFrom-Json

$expectedIds = @("10000089", "15304")
$knownCharacterName = [string]$official.data.list[0].name
$knownWeaponName = [string]$official.data.list[1].name
$unknownName = [string]$legacy.hk4e[0].list[2].name

# Pin the current v7.0 character that exposed the stale-metadata failure. The
# English alias keeps this PowerShell 5.1 test source ASCII-safe.
Assert-True ((Get-GenshinItemId -Name "Alyosha") -eq "10000148") "The pinned Alyosha item ID is missing or incorrect."

# Genshin's official response can omit item_id. Known public names must resolve
# deterministically without a network request, and the API conversion path must
# persist the resolved value.
for ($itemIndex = 0; $itemIndex -lt @($official.data.list).Count; $itemIndex++) {
    $item = $official.data.list[$itemIndex]
    Assert-True ($null -eq $item.PSObject.Properties["item_id"]) "The official-response fixture unexpectedly contains item_id."
    $expected = [string]$expectedIds[$itemIndex]
    Assert-True (-not [string]::IsNullOrWhiteSpace($expected)) "The fixture contains a name without an expected item ID."
    Assert-True ((Get-GenshinItemId -Name ([string]$item.name)) -eq $expected) "The Genshin item resolver returned the wrong item ID for a known name."

    $record = Convert-ApiItemToRecord -Item $item -Game "hk4e" -PoolType "301"
    Assert-True ([string]$record.item_id -eq $expected) "API conversion did not fill a missing Genshin item_id."
    Assert-True ([string]$record.id -eq [string]$item.id) "API conversion changed the record ID."
    Assert-True ([string]$record.name -eq [string]$item.name) "API conversion changed the item name."
}

$itemWithId = $official.data.list[0] | Select-Object *
$itemWithId | Add-Member -NotePropertyName item_id -NotePropertyValue "99999999"
$recordWithId = Convert-ApiItemToRecord -Item $itemWithId -Game "hk4e" -PoolType "301"
Assert-True ([string]$recordWithId.item_id -eq "99999999") "An item_id already supplied by the official API was overwritten."

$unknownItem = $official.data.list[0] | Select-Object * -ExcludeProperty item_id
$unknownItem.name = $unknownName
Assert-PublicError -Code "unresolved_item_id" -Message "The item resolver accepted an unknown Genshin name." -Action {
    [void](Get-GenshinItemId -Name $unknownName)
}
Assert-PublicError -Code "unresolved_item_id" -Message "An unknown Genshin name did not fail with unresolved_item_id." -Action {
    [void](Convert-ApiItemToRecord -Item $unknownItem -Game "hk4e" -PoolType "301")
}

# Repair an old local archive in memory. Known names are migrated, unknown names
# remain intact and incomplete, and records belonging to other games are never
# discarded or rewritten.
$beforeCounts = @{
    hk4e = Get-GameRecordCount -Archive $legacy -Game "hk4e"
    hkrpg = Get-GameRecordCount -Archive $legacy -Game "hkrpg"
    nap = Get-GameRecordCount -Archive $legacy -Game "nap"
}
$beforeStarRail = $legacy.hkrpg | ConvertTo-Json -Depth 16 -Compress
$beforeGenshinIds = @($legacy.hk4e | ForEach-Object { $_.list } | ForEach-Object { [string]$_.id } | Sort-Object)

$repair = Repair-GenshinItemIds -Archive $legacy
Assert-True ($null -ne $repair.Archive) "Repair-GenshinItemIds did not return the repaired archive."
Assert-True ([int]$repair.Repaired -eq 2) "The repair did not report exactly two known Genshin items."
Assert-True ([int]$repair.Unresolved -eq 1) "The repair did not report exactly one unknown Genshin item."

$repaired = $repair.Archive
foreach ($game in @("hk4e", "hkrpg", "nap")) {
    Assert-True ((Get-GameRecordCount -Archive $repaired -Game $game) -eq $beforeCounts[$game]) "Repair changed the $game record count."
}
Assert-True (($repaired.hkrpg | ConvertTo-Json -Depth 16 -Compress) -eq $beforeStarRail) "Repair changed another game's account or records."
$afterGenshinIds = @($repaired.hk4e | ForEach-Object { $_.list } | ForEach-Object { [string]$_.id } | Sort-Object)
Assert-True ((Compare-Object $beforeGenshinIds $afterGenshinIds).Count -eq 0) "Repair removed or replaced a Genshin record ID."

$repairedItems = @($repaired.hk4e | ForEach-Object { $_.list })
Assert-True ([string]($repairedItems | Where-Object name -eq $knownCharacterName | Select-Object -First 1).item_id -eq "10000089") "Repair did not resolve the known character."
Assert-True ([string]($repairedItems | Where-Object name -eq $knownWeaponName | Select-Object -First 1).item_id -eq "15304") "Repair did not resolve the known weapon."
$unresolved = $repairedItems | Where-Object name -eq $unknownName | Select-Object -First 1
Assert-True ($null -ne $unresolved) "Repair discarded the unknown Genshin record."
Assert-True ([string]::IsNullOrWhiteSpace([string]$unresolved.item_id)) "Repair invented an item_id for an unknown Genshin record."

$secondRepair = Repair-GenshinItemIds -Archive $repaired
Assert-True ([int]$secondRepair.Repaired -eq 0) "A second repair was not idempotent."
Assert-True ([int]$secondRepair.Unresolved -eq 1) "A second repair lost the unresolved-item report."

Assert-PublicError -Code "incomplete_item_metadata" -Status 409 -Message "UIGF export accepted an archive with an unresolved item_id." -Action {
    Assert-ArchiveExportable -Archive $repaired
}

$complete = $repaired | ConvertTo-Json -Depth 32 | ConvertFrom-Json
$complete.hk4e[0].list = @($complete.hk4e[0].list | Where-Object { $_.name -ne $unknownName })
Assert-ArchiveExportable -Archive $complete

Write-Output "item ID regression: missing official IDs, safe legacy repair, unknown-name preservation, isolation, and strict export passed"
