#requires -Version 5.1

[CmdletBinding()]
param()

# Finding the history link on the computer, and turning it into API requests.

. (Join-Path $PSScriptRoot "service-fixture.ps1")
$fixtureRoot = New-ServiceFixture -Name "capture"
. (Join-Path $fixtureRoot "local\StarDustArchive.ps1")

function Assert-Rejected {
    param([scriptblock]$Action, [string]$Message)
    $rejected = $false
    try { [void](& $Action) } catch { $rejected = $true }
    if (-not $rejected) { throw $Message }
}

function New-Url {
    param([string]$Key, [int]$Padding = 0, [string]$Extra = "")
    $authKey = $Key + ("k" * $Padding)
    return "https://public-operation-hkrpg-sg.hoyoverse.com/common/hkrpg_gacha_record/api/getGachaLog?authkey=$authKey&authkey_ver=1&sign_type=2&auth_appid=webview_gacha&game_biz=hkrpg_global&lang=zh-tw&region=prod_official_asia$Extra"
}

function Get-Key { param($Item) return ([string]$Item.Captured.Query["authkey"]).TrimEnd("k") }

# --- Synthetic Chromium block files -----------------------------------------
function New-BlockFile {
    param([int]$Number, [int]$BlockSize, [int]$Blocks)
    $bytes = New-Object byte[] (8192 + ($BlockSize * $Blocks))
    [BitConverter]::GetBytes([uint32]3238316739).CopyTo($bytes, 0)
    [BitConverter]::GetBytes([int16]$Number).CopyTo($bytes, 8)
    [BitConverter]::GetBytes([int]$BlockSize).CopyTo($bytes, 12)
    return ,$bytes
}

function Set-CacheEntry {
    param([byte[]]$Index, [int]$Block, [DateTime]$Created, [string]$Url, [byte[]]$KeyFile, [int]$KeyBlock)
    $start = 8192 + (256 * $Block)
    $key = [Text.Encoding]::ASCII.GetBytes($Url)
    [BitConverter]::GetBytes([long][Math]::Floor($Created.ToFileTimeUtc() / 10)).CopyTo($Index, $start + 24)
    [BitConverter]::GetBytes([int]$key.Length).CopyTo($Index, $start + 32)
    if ($null -eq $KeyFile) {
        $key.CopyTo($Index, $start + 96)
        return
    }
    $extraBlocks = [int][Math]::Ceiling($key.Length / 1024) - 1
    [byte[]]@(($KeyBlock -band 0xFF), ($KeyBlock -shr 8), 2, (0xB0 -bor $extraBlocks)) | ForEach-Object -Begin { $at = $start + 36 } -Process { $Index[$at] = $_; $at++ }
    $key.CopyTo($KeyFile, 8192 + (1024 * $KeyBlock))
}

try {
    # --- Which addresses are accepted ---------------------------------------
    $safeQuery = "authkey=FAKE_TEST_TOKEN&authkey_ver=1&sign_type=2&auth_appid=webview_gacha&game_biz=hkrpg_global&lang=zh-tw&region=prod_official_asia"
    foreach ($path in @("/common/hkrpg_gacha_record/api/getGachaLog", "/common/gacha_record/api/getGachaLog")) {
        Assert-Equal (Resolve-CapturedGachaUrl -Url "https://public-operation-hkrpg-sg.hoyoverse.com$path`?$safeQuery" -RequestedGame "hkrpg").Game "hkrpg" "A Star Rail API path was not accepted: $path"
    }
    $pages = @(
        @("hkrpg", "https://gs.hoyoverse.com/hkrpg/event/e20211215gacha-v2/index.html?$safeQuery#/log", "public-operation-hkrpg-sg.hoyoverse.com", "/common/hkrpg_gacha_record/api/getGachaLog"),
        @("hk4e", "https://gs.hoyoverse.com/genshin/event/e20190909gacha-v2/index.html?$($safeQuery.Replace('hkrpg_global', 'hk4e_global'))", "public-operation-hk4e-sg.hoyoverse.com", "/gacha_info/api/getGachaLog"),
        @("nap", "https://gs.hoyoverse.com/nap/event/e20230424gacha-v2/index.html?$($safeQuery.Replace('hkrpg_global', 'nap_global'))", "public-operation-nap-sg.hoyoverse.com", "/common/gacha_record/api/getGachaLog")
    )
    foreach ($page in $pages) {
        $resolved = Resolve-CapturedGachaUrl -Url $page[1] -RequestedGame $page[0]
        Assert-Equal $resolved.Uri.DnsSafeHost $page[2] "The $($page[0]) page was not rewritten to the fixed API host."
        Assert-Equal $resolved.Uri.AbsolutePath $page[3] "The $($page[0]) page was not rewritten to the API path."
    }
    Assert-Rejected { Resolve-CapturedGachaUrl -Url "https://evil.example/hkrpg/event/e20211215gacha-v2/index.html?$safeQuery" -RequestedGame "hkrpg" } "An untrusted host was accepted."
    Assert-Rejected { Resolve-CapturedGachaUrl -Url "https://gs.hoyoverse.com/hkrpg/event/not-gacha/index.html?$safeQuery" -RequestedGame "hkrpg" } "An untrusted page was accepted."
    Assert-Rejected { Resolve-CapturedGachaUrl -Url "http://public-operation-hkrpg-sg.hoyoverse.com/common/gacha_record/api/getGachaLog?$safeQuery" -RequestedGame "hkrpg" } "An unencrypted address was accepted."

    # --- What is asked from the API -----------------------------------------
    # A cached link can be the page's own "previous page" request.
    $rail = Resolve-CapturedGachaUrl -Url (New-Url -Key "A" -Extra "&gacha_type=12&page=4&begin_id=5&end_id=6&size=5") -RequestedGame "hkrpg"
    $request = New-GachaPageUri -Captured $rail -PoolType "11" -EndId "777"
    $query = ConvertFrom-QueryString -Query $request.Query
    foreach ($pair in @(@("gacha_type", "11"), @("page", "1"), @("size", "20"), @("end_id", "777"), @("version_switch", "3.4.0"), @("authkey", "A"))) {
        Assert-Equal $query[$pair[0]] $pair[1] "A Star Rail request has the wrong $($pair[0])."
    }
    Assert-True (-not $query.ContainsKey("begin_id")) "begin_id was kept, which reverses the paging direction."
    Assert-Equal $request.AbsolutePath "/common/hkrpg_gacha_record/api/getGachaLog" "Normal pools use the wrong endpoint."
    foreach ($type in @("21", "22")) {
        Assert-Equal (New-GachaPageUri -Captured $rail -PoolType $type -EndId "0").AbsolutePath "/common/hkrpg_gacha_record/api/getLdGachaLog" "Collaboration pools use the wrong endpoint."
    }
    $zone = Resolve-CapturedGachaUrl -Url $pages[2][1] -RequestedGame "nap"
    $aliasQuery = ConvertFrom-QueryString -Query (New-GachaPageUri -Captured $zone -PoolType "103" -PoolAlias "13001" -EndId "0").Query
    Assert-Equal "$($aliasQuery['gacha_type'])/$($aliasQuery['real_gacha_type'])" "13001/103" "A ZZZ request does not match the history page."
    $fallbackQuery = ConvertFrom-QueryString -Query (New-GachaPageUri -Captured $zone -PoolType "1" -PoolAlias "1001" -EndId "0" -Fallback).Query
    Assert-True ((-not $fallbackQuery.ContainsKey("gacha_type")) -and ($fallbackQuery["real_gacha_type"] -eq "1")) "The ZZZ fallback request is wrong."
    $genshin = Resolve-CapturedGachaUrl -Url ($pages[1][1] -replace 'lang=zh-tw', 'lang=ko-kr') -RequestedGame "hk4e"
    Assert-Equal (ConvertFrom-QueryString -Query (New-GachaPageUri -Captured $genshin -PoolType "301" -EndId "0").Query)["lang"] "zh-tw" "Genshin is not asked for a language the index knows."
    foreach ($game in @("hk4e", "hkrpg", "nap")) {
        $types = @(Get-GachaPools -Game $game | ForEach-Object { $_.Type }) -join ","
        Assert-Equal $types @{ hk4e = "100,200,301,302,500"; hkrpg = "1,2,11,12,21,22"; nap = "1,2,3,5,102,103" }[$game] "The $game pool list changed."
    }

    # --- Links in text --------------------------------------------------------
    $everyCharacter = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789%2B%2F%3D"
    $alphabet = @(Find-GachaUrlsInText -Text "x $(New-Url -Key $everyCharacter) y" -Game "hkrpg")
    Assert-Equal $alphabet.Count 1 "A link was cut off by one of its letters."
    Assert-Equal $alphabet[0].Captured.Query["authkey"] ([Uri]::UnescapeDataString($everyCharacter)) "The key of a link was changed."
    $text = "$(New-Url -Key 'OLD') then $(New-Url -Key 'NEW') then $(New-Url -Key 'OLD' -Extra '&page=2') https://evil.example/?authkey=BAD"
    Assert-Equal (@(Find-GachaUrlsInText -Text $text -Game "hkrpg" | ForEach-Object { $_.Captured.Query["authkey"] }) -join ",") "OLD,NEW" "Links are not reported once each, last one first."
    $escaped = (New-Url -Key "JSON").Replace("/", "\/").Replace("&", "\u0026")
    Assert-Equal @(Find-GachaUrlsInText -Text "{`"url`":`"$escaped`"}" -Game "hkrpg").Count 1 "A link inside JSON was not recognised."
    Assert-Equal @(Find-GachaUrlsInText -Text "" -Game "hkrpg").Count 0 "Empty text is not handled."

    # --- Links in the cache, newest first by the time they were opened --------
    $gameRoot = Join-Path $fixtureRoot "Custom Star Rail"
    $dataPath = Join-Path $gameRoot "StarRail_Data"
    $cacheRoot = Join-Path $dataPath "webCaches"
    $newCache = Join-Path $cacheRoot "2.54.0.0\Cache\Cache_Data"
    $oldCache = Join-Path $cacheRoot "2.9.0.0\Cache\Cache_Data"
    foreach ($directory in @($newCache, $oldCache, (Join-Path $cacheRoot "not-a-version"))) { [void](New-Item -ItemType Directory -Path $directory -Force) }
    $now = [DateTime]::UtcNow
    $index = New-BlockFile -Number 1 -BlockSize 256 -Blocks 40
    $keys = New-BlockFile -Number 2 -BlockSize 1024 -Blocks 300
    # Block order deliberately disagrees with the time order.
    Set-CacheEntry -Index $index -Block 3 -Created $now.AddMinutes(-5) -Url "1/0/$(New-Url -Key 'NEWEST')"
    Set-CacheEntry -Index $index -Block 9 -Created $now.AddHours(-3) -Url "1/0/$(New-Url -Key 'LONG' -Padding 1500)" -KeyFile $keys -KeyBlock 259
    Set-CacheEntry -Index $index -Block 14 -Created $now.AddDays(-20) -Url "1/0/$(New-Url -Key 'OLDEST')"
    [IO.File]::WriteAllBytes((Join-Path $newCache "data_1"), $index)
    [IO.File]::WriteAllBytes((Join-Path $newCache "data_2"), $keys)
    [IO.File]::WriteAllText((Join-Path $newCache "index"), "x")
    # A future cache format without block files still gets searched.
    [IO.File]::WriteAllText((Join-Path $oldCache "f_000001"), "body $(New-Url -Key 'OTHERFILE') end")

    $directories = @(Get-WebCacheDirectories -DataPaths @($dataPath))
    Assert-Equal ($directories -join "|") "$newCache|$oldCache" "Cache versions are not ordered by number."
    $cached = @((Get-CacheDirectoryGachaUrls -Directory $newCache -Game "hkrpg" -MaximumBytes 64MB).Candidates | Sort-Object ObservedAt -Descending)
    Assert-Equal (@($cached | ForEach-Object { Get-Key $_ }) -join ",") "NEWEST,LONG,OLDEST" "Cached links are not ordered by the time they were opened."
    Assert-True (@($cached | Where-Object { -not $_.TimeKnown }).Count -eq 0) "The time of a cache entry was not found."
    Assert-True ([Math]::Abs(($cached[1].ObservedAt - $now.AddHours(-3)).TotalSeconds) -lt 1) "The time of a long key was read wrongly."

    # --- Finding the game -----------------------------------------------------
    $log = Join-Path $fixtureRoot "Player.log"
    [IO.File]::WriteAllText($log, "Loading player data from $dataPath\data.unity3d`r`n" + ("x" * 8192) + "`r`n$(New-Url -Key 'LONG' -Padding 1500)")
    $sample = Read-BoundedFileSampleText -Path $log -MaximumBytes 6000
    Assert-Equal (@(Get-ValidatedDataPathsFromLog -Text $sample -Game "hkrpg") -join "|") $dataPath "The start of a large log was not read."
    Assert-Equal @(Find-GachaUrlsInText -Text $sample -Game "hkrpg").Count 1 "The end of a large log was not read."
    $emptyLog = Join-Path $fixtureRoot "output_log.txt"
    [IO.File]::WriteAllText($emptyLog, "")

    # HoYoPlay has already renamed its registry folder once (1_0 to 1_1).
    $registryRoot = "Software\StarDustArchive-Test-$([Guid]::NewGuid().ToString('N'))"
    try {
        $registryKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey("$registryRoot\Cognosphere\HYP\9_7\hkrpg_global")
        $registryKey.SetValue("GameInstallPath", $gameRoot)
        $registryKey.Dispose()
        Assert-Equal (@(Get-HypRegisteredDataPaths -Game "hkrpg" -RegistryRoot $registryRoot) -join "|") $dataPath "A future HoYoPlay registry folder was not found."
        Assert-Equal @(Get-HypRegisteredDataPaths -Game "nap" -RegistryRoot $registryRoot).Count 0 "A game was found under another game's id."
    } finally {
        [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($registryRoot, $false)
    }

    # v1.1.1 crashed here whenever a source returned nothing, for every game.
    # One path from each source was joined into a single long string.
    function Get-RunningGameDataPaths { param($Game) if ($script:Running) { return $script:Running } }
    function Get-HypRegisteredDataPaths { param($Game) if ($script:Registered) { return $script:Registered } }
    foreach ($script:Running in @($null, $cacheRoot)) {
        foreach ($script:Registered in @($null, $dataPath, @($dataPath, $gameRoot))) {
            $paths = @(Get-DefaultInstallDataPaths -Game "hkrpg")
            foreach ($expected in @(@($script:Running) + @($script:Registered) | Where-Object { $_ })) {
                Assert-True ($paths -contains $expected) "An install path was lost: $expected"
            }
        }
    }

    # --- Everything together --------------------------------------------------
    function Get-StandardGameLogs { param($Game) return @((Get-Item -LiteralPath $emptyLog), (Get-Item -LiteralPath $log)) }
    function Get-DefaultInstallDataPaths { param($Game) return $dataPath }
    $discovery = Find-GachaUrlCandidates -Game "hkrpg"
    Assert-True $discovery.GameSeen "The installed game was not recognised."
    Assert-Equal (@($discovery.Candidates | ForEach-Object { Get-Key $_ }) -join ",") "NEWEST,LONG,OLDEST,OTHERFILE" "Links from logs and caches are not merged and ordered."
    Assert-Equal $discovery.Candidates[1].SourceKind "web_cache" "The exact cache time did not win over the log's."
    $journal = [IO.File]::ReadAllText($script:LogPath)
    Assert-True (-not $journal.Contains("NEWEST")) "A key was written to the diagnostic log."
    Assert-True (-not $journal.Contains($fixtureRoot)) "A full path was written to the diagnostic log."
} finally {
    Remove-ServiceFixture -Path $fixtureRoot
}

Write-Output "capture regression: trusted addresses, request parameters, link recognition, cache entry times, install discovery, and log privacy passed"
