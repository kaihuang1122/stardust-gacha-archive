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
    "Get-StandardGameMetadata",
    "Get-UserProfileRoot",
    "Resolve-GameRootToDataPaths",
    "Read-BoundedFileSampleText",
    "Get-ValidatedDataPathsFromLog",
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
$capturedAfterInvalid = Find-ValidGachaUrlInText -Text "$pageUrl https://evil.example/path?authkey=FAKE_TEST_TOKEN" -Game "hkrpg"
Assert-True ($null -ne $capturedAfterInvalid) "An invalid later URL prevented an earlier valid URL from being checked."

$linkedPool = New-GachaPageUri -Captured $captured -PoolType "21" -Page 1 -EndId "0"
Assert-True ($linkedPool.AbsolutePath -eq "/common/hkrpg_gacha_record/api/getLdGachaLog") "Linked-event pools were not routed to getLdGachaLog."
$normalPool = New-GachaPageUri -Captured $captured -PoolType "11" -Page 1 -EndId "0"
Assert-True ($normalPool.AbsolutePath -eq "/common/hkrpg_gacha_record/api/getGachaLog") "Normal pools were not routed to getGachaLog."

$genshinQuery = "authkey=FAKE_TEST_TOKEN&authkey_ver=1&sign_type=2&auth_appid=webview_gacha&game_biz=hk4e_global&lang=zh-tw&region=os_asia"
$genshinPage = Resolve-CapturedGachaUrl -Url "https://gs.hoyoverse.com/genshin/event/e20190909gacha-v2/index.html?$genshinQuery" -RequestedGame "hk4e"
Assert-True ($genshinPage.Uri.DnsSafeHost -eq "public-operation-hk4e-sg.hoyoverse.com") "The Genshin webview host was not rewritten."
Assert-True ($genshinPage.Uri.AbsolutePath -eq "/gacha_info/api/getGachaLog") "The Genshin webview path was not rewritten."

$napQuery = "authkey=FAKE_TEST_TOKEN&authkey_ver=1&sign_type=2&auth_appid=webview_gacha&game_biz=nap_global&lang=zh-tw&region=prod_gf_jp"
$napPage = Resolve-CapturedGachaUrl -Url "https://gs.hoyoverse.com/nap/event/e20230424gacha-v2/index.html?$napQuery" -RequestedGame "nap"
Assert-True ($napPage.Uri.DnsSafeHost -eq "public-operation-nap-sg.hoyoverse.com") "The ZZZ webview host was not rewritten."
Assert-True ($napPage.Uri.AbsolutePath -eq "/common/gacha_record/api/getGachaLog") "The ZZZ webview path was not rewritten."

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
    $newerVersionCache = Join-Path $fixtureRoot "StarRail_Data\webCaches\2.50.0.0\Cache\Cache_Data"
    New-Item -ItemType Directory -Path $newerVersionCache -Force | Out-Null
    $newerData2 = Join-Path $newerVersionCache "data_2"
    [IO.File]::WriteAllText($newerData2, "newer semantic version")
    (Get-Item -LiteralPath $newerData2).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-2)
    $candidates = @(Get-BoundedCacheCandidates -DataPaths @((Join-Path $fixtureRoot "StarRail_Data")))
    Assert-True ($candidates.Count -gt 0) "No cache candidates were returned."
    Assert-True ($candidates[0].Name -eq "data_2") "data_2 was not prioritized over newer f_* entries."
    Assert-True ($candidates[0].FullName -match '2\.50\.0\.0') "Cache versions were not ordered semantically."
    Assert-True (@($candidates | Where-Object { $_.Name -eq "data_2" }).Count -eq 2) "A versioned data_2 file was missing or duplicated."

    $customRoot = Join-Path $fixtureRoot "Custom Star Rail"
    $customData = Join-Path $customRoot "StarRail_Data"
    New-Item -ItemType Directory -Path $customData -Force | Out-Null
    $resolvedCustom = @(Resolve-GameRootToDataPaths -Root $customRoot -Game "hkrpg")
    Assert-True ($resolvedCustom.Count -eq 1) "A custom game root did not resolve to its data folder."

    $largeLog = Join-Path $fixtureRoot "Player.log"
    $headLine = "Loading player data from $customData\data.unity3d`r`n"
    $padding = "x" * 8192
    [IO.File]::WriteAllText($largeLog, $headLine + $padding)
    $sample = Read-BoundedFileSampleText -Path $largeLog -MaximumBytes 1024
    $pathsFromHead = @(Get-ValidatedDataPathsFromLog -Text $sample -Game "hkrpg")
    Assert-True ($pathsFromHead.Count -eq 1) "The head of a large Player.log was not sampled for a custom path."
} finally {
    if (Test-Path -LiteralPath $fixtureRoot) {
        Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
    }
}

Write-Output "capture regression: profile fallback, current/legacy endpoints, webview rewrite, linked pools, cache priority, and rejection checks passed"
