#requires -Version 5.1

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$sourcePath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\local\StarDustArchive.ps1"))
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw "StarDustArchive.ps1 has PowerShell parse errors." }

$definitions = @($ast.FindAll({
    param($node)
    return $node -is [Management.Automation.Language.FunctionDefinitionAst]
}, $true))
$requiredFunctions = @(
    "Get-ArchiveStatistics",
    "Update-ArchiveStatisticsCache",
    "Get-ArchiveStatusStatistics"
)
foreach ($functionName in $requiredFunctions) {
    $definition = $definitions | Where-Object { $_.Name -eq $functionName } | Select-Object -First 1
    if ($null -eq $definition) { throw "Missing function under test: $functionName" }
    Invoke-Expression $definition.Extent.Text
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function New-TestArchive {
    param(
        [int]$Hk4eRecords,
        [int]$HkrpgRecords,
        [int]$NapRecords
    )

    return [pscustomobject][ordered]@{
        hk4e = @([pscustomobject]@{ uid = "1"; list = @(1..$Hk4eRecords) })
        hkrpg = @([pscustomobject]@{ uid = "2"; list = @(1..$HkrpgRecords) })
        nap = @([pscustomobject]@{ uid = "3"; list = @(1..$NapRecords) })
    }
}

$handler = $definitions | Where-Object { $_.Name -eq "Handle-ApiRequest" } | Select-Object -First 1
Assert-True ($null -ne $handler) "Handle-ApiRequest is missing."
$statusBranch = $handler.Body.FindAll({
    param($node)
    return ($node -is [Management.Automation.Language.IfStatementAst]) -and ($node.Extent.Text -match '/api/status')
}, $true) | Select-Object -First 1
Assert-True ($null -ne $statusBranch) "The /api/status branch is missing."
Assert-True ($statusBranch.Extent.Text -match 'Get-ArchiveStatusStatistics') "The /api/status branch does not use the statistics snapshot."
Assert-True ($statusBranch.Extent.Text -notmatch '\bRead-Archive\b') "The /api/status branch still performs a full archive read."

$saveDefinition = $definitions | Where-Object { $_.Name -eq "Save-Archive" } | Select-Object -First 1
$readDefinition = $definitions | Where-Object { $_.Name -eq "Read-Archive" } | Select-Object -First 1
Assert-True ($saveDefinition.Extent.Text -match 'Update-ArchiveStatisticsCache') "Successful archive saves do not refresh the status snapshot."
Assert-True ($readDefinition.Extent.Text -match 'Update-ArchiveStatisticsCache') "Successful archive reads do not refresh the status snapshot."

$script:ReadArchiveCalls = 0
$script:FallbackArchive = New-TestArchive -Hk4eRecords 2 -HkrpgRecords 3 -NapRecords 4
function Read-Archive {
    $script:ReadArchiveCalls++
    return $script:FallbackArchive
}

$script:ArchiveStatisticsCache = $null
$fallback = Get-ArchiveStatusStatistics
Assert-True ($script:ReadArchiveCalls -eq 1) "An empty snapshot did not use the defensive archive-read fallback exactly once."
Assert-True ([int]$fallback.records -eq 9) "The fallback snapshot returned the wrong total."

$largeArchive = New-TestArchive -Hk4eRecords 1227 -HkrpgRecords 1469 -NapRecords 1
[void](Update-ArchiveStatisticsCache -Archive $largeArchive)
$beforeCalls = $script:ReadArchiveCalls
$elapsed = (Measure-Command {
    for ($index = 0; $index -lt 1000; $index++) {
        [void](Get-ArchiveStatusStatistics)
    }
}).TotalMilliseconds
$snapshot = Get-ArchiveStatusStatistics

Assert-True ($script:ReadArchiveCalls -eq $beforeCalls) "A populated status snapshot unexpectedly re-read the archive."
Assert-True ([int]$snapshot.accounts -eq 3) "The status snapshot returned the wrong account count."
Assert-True ([int]$snapshot.records -eq 2697) "The status snapshot returned the wrong record count."
Assert-True ([int]$snapshot.games.hk4e.records -eq 1227) "The Genshin count is inconsistent."
Assert-True ([int]$snapshot.games.hkrpg.records -eq 1469) "The Star Rail count is inconsistent."
Assert-True ([int]$snapshot.games.nap.records -eq 1) "The Zenless Zone Zero count is inconsistent."
Assert-True ($elapsed -lt 2000) "One thousand cached status reads took too long ($([math]::Round($elapsed, 1)) ms)."

Write-Output "status cache regression: fast path, fallback, refresh hooks, and 2,697-record consistency passed ($([math]::Round($elapsed, 1)) ms / 1000 reads)"
