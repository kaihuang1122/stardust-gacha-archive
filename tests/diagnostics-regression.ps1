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
    "ConvertTo-SafeLogText",
    "ConvertTo-SafeLogDetails",
    "Test-SafeLogPath",
    "Rotate-RunLogIfNeeded",
    "Write-RunLog",
    "Get-DiagnosticLogBytes"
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

$fixtureRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\work\diagnostics-regression-$([Guid]::NewGuid().ToString('N'))"))
$allowedWorkRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\work"))
if (-not $fixtureRoot.StartsWith($allowedWorkRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Unexpected fixture path."
}

$script:ProjectRoot = $fixtureRoot
$script:LogRoot = Join-Path $fixtureRoot "logs"
$script:LogPath = Join-Path $script:LogRoot "service.jsonl"
$script:MaxLogBytes = 1024
$script:MaxLogFiles = 5
$script:LogHealthy = $true
$script:LogWarningShown = $false
$script:LastLogEventAt = $null
$script:SessionId = "test-session"
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false
$secret = "FAKE_SECRET_MUST_NOT_APPEAR"

try {
    $samples = @(
        "https://example.invalid/path?authkey=$secret&x=1",
        "AUTHKEY=$secret",
        "authkey%3D$secret",
        "{`"authkey`":`"$secret`"}",
        "Authorization: Bearer-$secret"
    )
    foreach ($sample in $samples) {
        $safe = ConvertTo-SafeLogText -Value $sample
        Assert-True (-not $safe.Contains($secret)) "A secret survived text sanitization."
    }

    $safeDetails = ConvertTo-SafeLogDetails -Details ([ordered]@{
        requestBody = "authkey=$secret"
        count = 3
        note = "token=$secret"
    })
    Assert-True ($safeDetails.requestBody -eq "<blocked>") "A forbidden detail key was not blocked."
    Assert-True (-not ([string]$safeDetails.note).Contains($secret)) "A detail value was not sanitized."

    for ($index = 0; $index -lt 80; $index++) {
        Write-RunLog -Level Info -Event "test.event" -DiagnosticId "diag-$index" -Message "authkey=$secret event $index" -Details ([ordered]@{
            count = $index
            requestBody = "https://example.invalid/?authkey=$secret"
        })
    }

    $files = @($script:LogPath, "$($script:LogPath).1", "$($script:LogPath).2", "$($script:LogPath).3", "$($script:LogPath).4") |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }
    Assert-True ($files.Count -le 5) "Log rotation retained too many files."
    Assert-True ($files.Count -ge 2) "Log rotation did not occur."
    foreach ($file in $files) {
        $content = [IO.File]::ReadAllText($file, $script:Utf8NoBom)
        Assert-True (-not $content.Contains($secret)) "A rotated log contains the fake secret."
        foreach ($line in @($content -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
            [void]($line | ConvertFrom-Json)
        }
    }
    $download = [Text.Encoding]::UTF8.GetString((Get-DiagnosticLogBytes))
    Assert-True (-not $download.Contains($secret)) "The diagnostic download contains the fake secret."
} finally {
    if (Test-Path -LiteralPath $fixtureRoot) {
        Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
    }
}

Write-Output "diagnostics regression: redaction, blocked fields, JSONL rotation, and safe download passed"
