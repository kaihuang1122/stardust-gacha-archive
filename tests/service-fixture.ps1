#requires -Version 5.1

# Shared by the PowerShell regression tests. Each test gets its own copy of the
# service script without the final start block: dot-sourcing the copy defines
# every function and points every path into a temporary folder.
#
#   . (Join-Path $PSScriptRoot "service-fixture.ps1")
#   $fixtureRoot = New-ServiceFixture -Name "example"
#   . (Join-Path $fixtureRoot "local\StarDustArchive.ps1")

$ErrorActionPreference = "Stop"

function New-ServiceFixture {
    param([Parameter(Mandatory = $true)][ValidatePattern('^[a-z-]+$')][string]$Name)

    $localRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\local"))
    $tokens = $null
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $localRoot "StarDustArchive.ps1"), [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) { throw "StarDustArchive.ps1 has PowerShell parse errors: $($parseErrors[0].Message)" }
    $startBlock = $ast.EndBlock.Statements[$ast.EndBlock.Statements.Count - 1]
    if ($startBlock.Extent.Text -notmatch '^try \{\s+Start-StarDustArchiveService\s') {
        throw "StarDustArchive.ps1 no longer ends with its start block."
    }

    # Two extra levels keep the search for older versions, which looks beside the
    # app folder and one level up, away from the fixtures of other tests.
    $root = Join-Path ([IO.Path]::GetTempPath()) "stardust-test-$Name-$([Guid]::NewGuid().ToString('N'))\current\app"
    $copyRoot = Join-Path $root "local"
    [void](New-Item -ItemType Directory -Path $copyRoot -Force)
    Copy-Item -LiteralPath (Join-Path $localRoot "metadata") -Destination $copyRoot -Recurse
    $functionsOnly = $ast.Extent.Text.Substring(0, $startBlock.Extent.StartOffset - $ast.Extent.StartOffset)
    [IO.File]::WriteAllText((Join-Path $copyRoot "StarDustArchive.ps1"), $functionsOnly, (New-Object Text.UTF8Encoding -ArgumentList $true))
    return $root
}

function Remove-ServiceFixture {
    param([Parameter(Mandatory = $true)][string]$Path)

    $root = Split-Path -Parent (Split-Path -Parent ([IO.Path]::GetFullPath($Path)))
    $allowed = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) "stardust-test-"))
    if (-not $root.StartsWith($allowed, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to remove an unexpected path: $root"
    }
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ([string]$Actual -cne [string]$Expected) { throw "$Message (expected '$Expected', got '$Actual')" }
}

function Assert-PublicError {
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Action,
        [Parameter(Mandatory = $true)][string]$Code,
        [Parameter(Mandatory = $true)][string]$Message
    )

    $actual = $null
    try {
        [void](& $Action)
    } catch {
        $actual = Get-PublicErrorInfo -ErrorRecord $_
    }
    if ($null -eq $actual) { throw "$Message (nothing was thrown)" }
    Assert-Equal $actual.Code $Code $Message
    return $actual
}
