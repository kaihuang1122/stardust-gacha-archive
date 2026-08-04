#requires -Version 5.1

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$sourcePath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\local\StarDustArchive.ps1"))
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw "StarDustArchive.ps1 has PowerShell parse errors." }

$requiredFunctions = @("Throw-PublicError", "Get-PublicErrorInfo", "Get-ObjectValue", "Invoke-ArchiveSync")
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

function Write-RunLog { param($Level, $Event, $DiagnosticId, $Game, $Code, $Message, $Details) }

function Resolve-CapturedGachaUrl {
    param($Url, $RequestedGame)
    return [pscustomobject]@{ Game = if ($RequestedGame) { $RequestedGame } else { "nap" } }
}

function Find-CapturedGachaUrl {
    param($Game, $DiagnosticId)
    $script:ScannedGames += $Game
    switch ($script:Scenario) {
        "one_found" {
            if ($Game -eq "hk4e") { throw "simulated inaccessible install" }
            if ($Game -eq "hkrpg") { return [pscustomobject]@{ Game = "hkrpg" } }
            return $null
        }
        "partial_stale" {
            if ($Game -eq "hkrpg") { return [pscustomobject]@{ Game = "hkrpg" } }
            if ($Game -eq "nap") { return [pscustomobject]@{ Game = "nap" } }
            return $null
        }
        "all_stale" {
            if ($Game -in @("hkrpg", "nap")) { return [pscustomobject]@{ Game = $Game } }
            return $null
        }
    }
    return $null
}

function Sync-OneGame {
    param($Captured, $BaseArchive)
    if (($script:Scenario -in @("partial_stale", "all_stale", "manual_stale")) -and ($Captured.Game -eq "nap")) {
        Throw-PublicError -Status 401 -Code "gacha_url_expired" -Message "expired candidate"
    }
    if (($script:Scenario -eq "all_stale") -and ($Captured.Game -eq "hkrpg")) {
        Throw-PublicError -Status 401 -Code "gacha_url_expired" -Message "expired candidate"
    }
    return [pscustomobject]@{
        Archive = [pscustomobject]@{ marker = [string]$Captured.Game }
        Game = [string]$Captured.Game
        Pages = 2
    }
}

function Merge-UigfArchives {
    param($Base, $Incoming)
    return [pscustomobject]@{ Archive = $Incoming; Added = 4 }
}

$script:LastSyncAt = $null
$script:ScannedGames = @()
$baseArchive = [pscustomobject]@{ marker = "base" }

$script:Scenario = "one_found"
$one = Invoke-ArchiveSync -Body ([pscustomobject]@{}) -BaseArchive $baseArchive -DiagnosticId "diag-one"
Assert-True ($one.Archive.marker -eq "hkrpg") "The one discovered game was not kept."
Assert-True ($one.Results.Count -eq 3) "Automatic all-game results did not report every game."
Assert-True (($one.Results | Where-Object game -eq "hkrpg").status -eq "synced") "The discovered game was not synced."
Assert-True (($one.Results | Where-Object game -eq "nap").status -eq "not_found") "A missing game was not skipped."
Assert-True (($one.Results | Where-Object game -eq "hk4e").status -eq "scan_failed") "A scan exception was not isolated."

$script:ScannedGames = @()
$targeted = Invoke-ArchiveSync -Body ([pscustomobject]@{ game = "hkrpg" }) -BaseArchive $baseArchive -DiagnosticId "diag-targeted"
Assert-True ($script:ScannedGames.Count -eq 1) "Targeted automatic sync scanned more than one game."
Assert-True ($script:ScannedGames[0] -eq "hkrpg") "Targeted automatic sync scanned the wrong game."
Assert-True ($targeted.Results.Count -eq 1) "Targeted automatic sync reported unrelated games."
Assert-True ($targeted.Results[0].game -eq "hkrpg") "Targeted automatic sync returned the wrong game."

$script:Scenario = "partial_stale"
$partial = Invoke-ArchiveSync -Body ([pscustomobject]@{}) -BaseArchive $baseArchive -DiagnosticId "diag-partial"
Assert-True ($partial.Archive.marker -eq "hkrpg") "A successful game was lost after another stale URL failed."
Assert-True (($partial.Results | Where-Object game -eq "nap").status -eq "failed") "The stale game was not reported as failed."

$script:Scenario = "all_stale"
$allFailed = $false
try {
    [void](Invoke-ArchiveSync -Body ([pscustomobject]@{}) -BaseArchive $baseArchive -DiagnosticId "diag-all-stale")
} catch {
    $allFailed = (Get-PublicErrorInfo -ErrorRecord $_).Code -eq "gacha_url_expired"
}
Assert-True $allFailed "All stale candidates did not return a concrete failure."

$script:Scenario = "manual_stale"
$manualFailed = $false
try {
    [void](Invoke-ArchiveSync -Body ([pscustomobject]@{ game = "nap"; url = "https://example.invalid/fake" }) -BaseArchive $baseArchive -DiagnosticId "diag-manual")
} catch {
    $manualFailed = (Get-PublicErrorInfo -ErrorRecord $_).Code -eq "gacha_url_expired"
}
Assert-True $manualFailed "Manual single-URL sync did not remain fail-fast."

Write-Output "auto sync regression: targeted single-game scan, missing games skip, stale isolation, all-failed error, and manual fail-fast passed"
