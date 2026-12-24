#requires -Version 5.1

[CmdletBinding()]
param()

# Copies a working gacha link for other sites. The clipboard, the search on this
# computer and the official server are stand-ins.

. (Join-Path $PSScriptRoot "service-fixture.ps1")
$fixtureRoot = New-ServiceFixture -Name "link-copy"
. (Join-Path $fixtureRoot "local\StarDustArchive.ps1")

$script:Clipboard = ""
$script:Discovered = $null
$script:Server = @{}   # authkey -> expired, down, or @{ pool = uid }
$script:Requested = New-Object System.Collections.ArrayList

function Set-ClipboardSecret { param([string]$Text) $script:Clipboard = $Text }
function Wait-SyncDelay { param([int]$Milliseconds) }

function Find-GachaUrlCandidates {
    param($Game, $DiagnosticId)
    if ($script:Discovered -is [string]) { throw $script:Discovered }
    return $script:Discovered
}

function Invoke-GachaPage {
    param($Client, [Uri]$Uri, [switch]$OptionalPool, [switch]$Once)
    $query = ConvertFrom-QueryString -Query $Uri.Query
    $pool = if ($query.ContainsKey("real_gacha_type")) { $query["real_gacha_type"] } else { $query["gacha_type"] }
    [void]$script:Requested.Add("$($query["authkey"])/$pool")
    $answer = $script:Server[[string]$query["authkey"]]
    if ($answer -eq "expired") { Throw-PublicError -Status 401 -Code "gacha_url_expired" -Message "expired" }
    if ($answer -eq "down") { Throw-PublicError -Status 502 -Code "upstream_unreachable" -Message "down" }
    $uid = $answer[[string]$pool]
    return [pscustomobject]@{ list = @(if ($uid) { [pscustomobject]@{ uid = $uid; id = "1" } }) }
}

function New-Link {
    param([string]$Url, [string]$Game = "hk4e", [double]$HoursAgo = 1)
    return [pscustomobject]@{
        Captured = Resolve-CapturedGachaUrl -Url $Url -RequestedGame $Game
        ObservedAt = [DateTime]::UtcNow.AddHours(-$HoursAgo)
        TimeKnown = $true
        SourceKind = "web_cache"
        FileRole = "data_2"
    }
}

function Set-Links {
    param([object[]]$Links = @(), [bool]$GameSeen = $true)
    $script:Discovered = [pscustomobject]@{ Candidates = @($Links); GameSeen = $GameSeen }
    $script:Requested.Clear()
    $script:Clipboard = ""
}

try {
    # What a real link carries, on the page's address and on the API's.
    $noise = "win_mode=fullscreen&authkey_ver=1&sign_type=2&auth_appid=webview_gacha&init_type=301&gacha_id=x&timestamp=1&lang=zh-tw&device_type=pc&ext=%7b%22loc%22%3a1%7d&game_version=CNRELWin7.3.0&plat_type=pc&region=os_cht&device_model=SECRET-MODEL&os_system=Windows%2011&game_biz=hk4e_global"
    $page = "https://gs.hoyoverse.com/genshin/event/e20190909gacha-v3/index.html?$noise"
    $api = "https://public-operation-hk4e-sg.hoyoverse.com/gacha_info/api/getGachaLog?$noise&gacha_type=301&page=3&size=5&end_id=99"

    # The newest link is refused, so the next one is copied, reduced to what
    # another tool needs. Signs like + and = have to survive the trip.
    $script:Server = @{ "old" = "expired"; "a+b/c==" = @{ "200" = "100000001" } }
    Set-Links @((New-Link "$api&authkey=old" -HoursAgo 1), (New-Link "$page&authkey=a%2bb%2fc%3d%3d" -HoursAgo 5))
    $result = Copy-GachaLink -Game "hk4e" -DiagnosticId "copytest"
    Assert-Equal $script:Clipboard "https://public-operation-hk4e-sg.hoyoverse.com/gacha_info/api/getGachaLog?auth_appid=webview_gacha&authkey=a%2Bb%2Fc%3D%3D&authkey_ver=1&game_biz=hk4e_global&lang=zh-tw&region=os_cht&sign_type=2" "The copied link is wrong."
    Assert-Equal ($script:Requested -join ",") "old/100,a+b/c==/100,a+b/c==/200" "The links were not tried from the newest on, up to the first record."
    Assert-Equal "$($result.ok)/$($result.game)/$($result.uid)" "True/hk4e/100000001" "The result does not name the account."
    $hoursLeft = ([DateTime]::Parse($result.expiresAt, $null, [Globalization.DateTimeStyles]::RoundtripKind) - [DateTime]::UtcNow).TotalHours
    Assert-True (($hoursLeft -gt 18.9) -and ($hoursLeft -le 19)) "The time left is wrong: $hoursLeft hours."
    Assert-Equal (Resolve-CapturedGachaUrl -Url $script:Clipboard).Query["authkey"] "a+b/c==" "This program does not accept the link it copied."

    # The link is nowhere but in the clipboard.
    $log = [IO.File]::ReadAllText($script:LogPath)
    Assert-True $log.Contains('"link.copied"') "Copying a link was not logged."
    foreach ($text in @(($result | ConvertTo-Json), $log)) {
        foreach ($secret in @("a+b/c", "a%2", "a\u002b", "getGachaLog", "SECRET-MODEL")) {
            Assert-True (-not $text.Contains($secret)) "The link left a trace outside the clipboard."
        }
    }
    Assert-True (-not $log.Contains("100000001")) "The log holds the account."

    # Each game and region has its own server and path.
    foreach ($case in @(
        @("hk4e", "https://webstatic.mihoyo.com/hk4e/event/e20190909gacha-v3/index.html", "https://public-operation-hk4e.mihoyo.com/gacha_info/api/getGachaLog"),
        @("hkrpg", "https://public-operation-hkrpg-sg.hoyoverse.com/common/gacha_record/api/getLdGachaLog", "https://public-operation-hkrpg-sg.hoyoverse.com/common/hkrpg_gacha_record/api/getGachaLog"),
        @("nap", "https://public-operation-nap-sg.hoyoverse.com/common/gacha_record/api/getGachaLog", "https://public-operation-nap-sg.hoyoverse.com/common/gacha_record/api/getGachaLog")
    )) {
        $script:Server = @{ "k" = @{} }
        Set-Links @((New-Link "$($case[1])?authkey=k&authkey_ver=1&sign_type=2&real_gacha_type=2" -Game $case[0]))
        # An account without a single pull still has a working link.
        Assert-Equal (Copy-GachaLink -Game $case[0]).uid "" "An account was invented for $($case[0])."
        Assert-Equal $script:Clipboard "$($case[2])?authkey=k&authkey_ver=1&sign_type=2" "The link for $($case[0]) is wrong."
    }

    # Every failure has its own reason and leaves the clipboard alone.
    $script:Server = @{ "old" = "expired"; "older" = "expired"; "down" = "down" }
    Set-Links @((New-Link "$api&authkey=old" -HoursAgo 40), (New-Link "$api&authkey=older" -HoursAgo 300))
    $expired = Assert-PublicError -Code "gacha_url_expired" -Message "Expired links were not reported." -Action { Copy-GachaLink -Game "hk4e" }
    Assert-True $expired.Message.Contains([DateTime]::Now.AddHours(-40).ToString("yyyy/MM/dd", [Globalization.CultureInfo]::InvariantCulture)) "The message does not say when the link was opened."
    Set-Links @((New-Link "$api&authkey=down"), (New-Link "$api&authkey=old"))
    [void](Assert-PublicError -Code "upstream_unreachable" -Message "An outage was not reported." -Action { Copy-GachaLink -Game "hk4e" })
    Assert-Equal $script:Requested.Count 1 "Further links were tried although the server is down."
    Set-Links
    [void](Assert-PublicError -Code "gacha_url_not_found" -Message "A game without a link was not reported." -Action { Copy-GachaLink -Game "hk4e" })
    Set-Links -GameSeen $false
    [void](Assert-PublicError -Code "game_not_found" -Message "A missing game was not reported." -Action { Copy-GachaLink -Game "hk4e" })
    $script:Discovered = "simulated crash"
    [void](Assert-PublicError -Code "discovery_failed" -Message "A crash while searching looked like a missing link." -Action { Copy-GachaLink -Game "hk4e" })
    Assert-Equal $script:Clipboard "" "A failed copy changed the clipboard."
} finally {
    Remove-ServiceFixture -Path $fixtureRoot
}

Write-Output "link copy regression: newest working link, only the needed parts, no trace of it elsewhere, all games and regions, and every failure message passed"
