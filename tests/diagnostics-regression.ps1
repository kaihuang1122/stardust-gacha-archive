#requires -Version 5.1

[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot "service-fixture.ps1")
$fixtureRoot = New-ServiceFixture -Name "diagnostics"
. (Join-Path $fixtureRoot "local\StarDustArchive.ps1")

$script:MaxLogBytes = 1024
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
    Remove-ServiceFixture -Path $fixtureRoot
}

Write-Output "diagnostics regression: redaction, blocked fields, JSONL rotation, and safe download passed"
