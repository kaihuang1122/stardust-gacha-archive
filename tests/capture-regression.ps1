#requires -Version 5.1

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$sourcePath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\local\StarDustArchive.ps1"))
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) {
    throw "StarDustArchive.ps1 has PowerShell parse errors."
}

$requiredFunctions = @(
    "Throw-PublicError",
    "Get-ObjectValue",
    "ConvertTo-NormalizedLanguage",
    "ConvertFrom-QueryString",
    "ConvertTo-QueryString",
    "Get-OfficialEndpointGame",
    "Get-TrustedGachaPageGame",
    "ConvertTo-OfficialGachaApiUri",
    "Resolve-CapturedGachaUrl",
    "Find-ValidGachaUrlInText",
    "Get-UserProfileRoot",
    "Get-BoundedCacheCandidates",
    "New-GachaPageUri"
)
$definitions = @($ast.FindAll({
    param($node)
    return $node -is [Management.Automation.Language.FunctionDefinitionAst]
}, $true))
foreach ($functionName in $requiredFunctions) {
    $definition = $definitions | Where-Object { $_.Name -eq $functionName } | Select-Object -First 1
    if ($null -eq $definition) {
        throw "Missing function under test: $functionName"
    }
    Invoke-Expression $definition.Extent.Text
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Rejected {
    param([scriptblock]$Action, [string]$Message)
    $rejected = $false
    try { & $Action } catch { $rejected = $true }
    if (-not $rejected) { throw $Message }
}

$safeQuery = "authkey=FAKE_TEST_TOKEN&authkey_ver=1&sign_type=2&auth_appid=webview_gacha&game_biz=hkrpg_global&lang=zh-tw&region=prod_official_asia"
$newApi = Resolve-CapturedGachaUrl -Url "https://public-operation-hkrpg-sg.hoyoverse.com/common/hkrpg_gacha_record/api/getGachaLog?$safeQuery" -RequestedGame "hkrpg"
Assert-True ($newApi.Game -eq "hkrpg") "The current Star Rail API path was not accepted."

$legacyApi = Resolve-CapturedGachaUrl -Url "https://public-operation-hkrpg-sg.hoyoverse.com/common/gacha_record/api/getGachaLog?$safeQuery" -RequestedGame "hkrpg"
Assert-True ($legacyApi.Game -eq "hkrpg") "The legacy Star Rail API path was not accepted."

$pageUrl = "https://gs.hoyoverse.com/hkrpg/event/e20211215gacha-v2/index.html?$safeQuery#/log"
$captured = Find-ValidGachaUrlInText -Text "prefix $pageUrl suffix" -Game "hkrpg"
Assert-True ($null -ne $captured) "The trusted Star Rail webview page URL was not captured."
Assert-True ($captured.Uri.DnsSafeHost -eq "public-operation-hkrpg-sg.hoyoverse.com") "The webview URL was not rewritten to the fixed API host."
Assert-True ($captured.Uri.AbsolutePath -eq "/common/hkrpg_gacha_record/api/getGachaLog") "The webview URL was not rewritten to the current API path."

$linkedPool = New-GachaPageUri -Captured $captured -PoolType "21" -Page 1 -EndId "0"
Assert-True ($linkedPool.AbsolutePath -eq "/common/hkrpg_gacha_record/api/getLdGachaLog") "Linked-event pools were not routed to getLdGachaLog."
$normalPool = New-GachaPageUri -Captured $captured -PoolType "11" -Page 1 -EndId "0"
Assert-True ($normalPool.AbsolutePath -eq "/common/hkrpg_gacha_record/api/getGachaLog") "Normal pools were not routed to getGachaLog."

Assert-Rejected {
    Resolve-CapturedGachaUrl -Url "https://evil.example/hkrpg/event/e20211215gacha-v2/index.html?$safeQuery" -RequestedGame "hkrpg"
} "An untrusted webview host was accepted."
Assert-Rejected {
    Resolve-CapturedGachaUrl -Url "https://gs.hoyoverse.com/hkrpg/event/not-gacha/index.html?$safeQuery" -RequestedGame "hkrpg"
} "An untrusted webview path was accepted."

$profile = Get-UserProfileRoot
Assert-True (-not [string]::IsNullOrWhiteSpace($profile)) "The user profile fallback returned an empty path."

$fixtureRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\work\capture-regression-$([Guid]::NewGuid().ToString('N'))"))
$allowedWorkRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\work"))
if (-not $fixtureRoot.StartsWith($allowedWorkRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Unexpected fixture path."
}
$cacheData = Join-Path $fixtureRoot "StarRail_Data\webCaches\2.49.0.0\Cache\Cache_Data"
New-Item -ItemType Directory -Path $cacheData -Force | Out-Null
try {
    $data2 = Join-Path $cacheData "data_2"
    [IO.File]::WriteAllText($data2, "older priority block")
    (Get-Item -LiteralPath $data2).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-2)
    for ($index = 0; $index -lt 31; $index++) {
        $fileName = "f_{0:x6}" -f $index
        $path = Join-Path $cacheData $fileName
        [IO.File]::WriteAllText($path, "newer cache entry $index")
        (Get-Item -LiteralPath $path).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes($index)
    }
    $candidates = @(Get-BoundedCacheCandidates -DataPaths @((Join-Path $fixtureRoot "StarRail_Data")))
    Assert-True ($candidates.Count -gt 0) "No cache candidates were returned."
    Assert-True ($candidates[0].Name -eq "data_2") "data_2 was not prioritized over newer f_* entries."
    Assert-True (@($candidates | Where-Object { $_.Name -eq "data_2" }).Count -eq 1) "data_2 was missing or duplicated."
} finally {
    if (Test-Path -LiteralPath $fixtureRoot) {
        Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
    }
}

Write-Output "capture regression: profile fallback, current/legacy endpoints, webview rewrite, linked pools, cache priority, and rejection checks passed"
