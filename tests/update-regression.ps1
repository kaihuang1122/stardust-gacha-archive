#requires -Version 5.1

[CmdletBinding()]
param()

# Looks for releases and installs an item index and its pictures with a stand-in
# for GitHub.

. (Join-Path $PSScriptRoot "service-fixture.ps1")
$fixtureRoot = New-ServiceFixture -Name "update"
. (Join-Path $fixtureRoot "local\StarDustArchive.ps1")
[void][Reflection.Assembly]::LoadWithPartialName("System.Net.Http")

$script:Requests = New-Object System.Collections.ArrayList
$script:Answer = $null
$script:ImageAnswer = $null

function New-PrivateHttpClient {
    param([switch]$Release, [int]$TimeoutSeconds = 0)
    Assert-True ([bool]$Release) "GitHub was asked with the client for the official servers."
    $client = New-Object psobject
    $client | Add-Member -MemberType ScriptMethod -Name GetAsync -Value {
        param($Url)
        [void]$script:Requests.Add([string]$Url)
        if (([string]$Url).EndsWith("/item-images.zip")) { return $script:ImageAnswer }
        return $script:Answer
    }
    $client | Add-Member -MemberType ScriptMethod -Name Dispose -Value { }
    return $client
}

function New-HttpAnswer {
    param([string]$Text, [int]$Status = 200)
    $message = New-Object Net.Http.HttpResponseMessage -ArgumentList ([Enum]::ToObject([Net.HttpStatusCode], $Status))
    $message.Content = New-Object Net.Http.StringContent -ArgumentList $Text
    return $message
}

function Set-Answer {
    param([string]$Text, [int]$Status = 200)
    $script:Answer = [Threading.Tasks.Task]::FromResult([Net.Http.HttpResponseMessage](New-HttpAnswer -Text $Text -Status $Status))
}

function Set-ImageAnswer {
    param([byte[]]$Bytes, [int]$Status = 200)
    $message = New-HttpAnswer -Status $Status
    $message.Content = New-Object Net.Http.ByteArrayContent -ArgumentList (,$Bytes)
    $script:ImageAnswer = [Threading.Tasks.Task]::FromResult([Net.Http.HttpResponseMessage]$message)
}

function New-Release {
    param([string]$Tag, [string]$Digest = "", [string]$Asset = "item-index.json", [string]$ImageDigest = "", [switch]$Draft, [switch]$Prerelease)
    return [ordered]@{
        tag_name = $Tag
        draft = [bool]$Draft
        prerelease = [bool]$Prerelease
        assets = @(
            if ($Digest) { [ordered]@{ name = $Asset; digest = $Digest } }
            if ($ImageDigest) { [ordered]@{ name = "item-images.zip"; digest = $ImageDigest } }
        )
    }
}

function New-ImagePack {
    param([hashtable]$Pictures = @{}, [switch]$Empty)

    $stream = New-Object IO.MemoryStream
    $bundled = [IO.File]::ReadAllBytes($script:ItemImagePath)
    if (-not $Empty) { $stream.Write($bundled, 0, $bundled.Length) }
    $mode = if ($Empty) { [IO.Compression.ZipArchiveMode]::Create } else { [IO.Compression.ZipArchiveMode]::Update }
    $archive = New-Object IO.Compression.ZipArchive -ArgumentList $stream, $mode, $true
    foreach ($name in $Pictures.Keys) {
        if (-not $Empty) { $old = $archive.GetEntry($name); if ($null -ne $old) { $old.Delete() } }
        $content = [Text.Encoding]::ASCII.GetBytes($Pictures[$name])
        $target = $archive.CreateEntry($name).Open()
        $target.Write($content, 0, $content.Length)
        $target.Dispose()
    }
    $archive.Dispose()
    return ,$stream.ToArray()
}

function Get-Picture {
    param([string]$Key)
    $entry = (Get-ItemImages)[$Key]
    if ($null -eq $entry) { return "none" }
    $reader = New-Object IO.StreamReader -ArgumentList $entry.Open(), ([Text.Encoding]::ASCII)
    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
}

function Invoke-Check {
    param([object[]]$Releases)
    Set-Answer -Text (ConvertTo-Json -InputObject $Releases -Depth 5)
    Start-ReleaseCheck
    return Get-UpdateStatus
}

function New-IndexText {
    param([string]$Version, [string]$GenshinName = "", [string]$StarRailId = "")
    $index = [IO.File]::ReadAllText($script:ItemIndexPath, $script:Utf8NoBom) | ConvertFrom-Json
    $index.version = $Version
    if ($GenshinName) {
        $index.games.hk4e[0].items += ,@("99999999", 5, $GenshinName)
        $index.genshinNames += ,@("99999999", @($GenshinName))
    }
    if ($StarRailId) { $index.games.hkrpg[0].items += ,@($StarRailId, 5, "Newcomer") }
    return ($index | ConvertTo-Json -Depth 8 -Compress)
}

function Get-Digest {
    param($Content)
    $bytes = if ($Content -is [string]) { $script:Utf8NoBom.GetBytes($Content) } else { [byte[]]$Content }
    return "sha256:$((Get-Sha256 -Bytes $bytes).ToLowerInvariant())"
}

try {
    $someDigest = "sha256:" + ("ab" * 32)
    $bundled = Get-ItemIndex

    # --- Looking for releases -------------------------------------------------
    $status = Get-UpdateStatus
    Assert-Equal "$($status.checking)/$($status.checkedAt)/$($status.program)/$($status.itemIndex)" "False///" "Something was reported before the first check."

    # The answer may take a while. Until then nothing waits for it.
    $pending = New-Object 'Threading.Tasks.TaskCompletionSource[Net.Http.HttpResponseMessage]'
    $script:Answer = $pending.Task
    Start-ReleaseCheck
    Start-ReleaseCheck
    Assert-Equal $script:Requests.Count 1 "A second check started while one was running."
    Assert-Equal $script:Requests[0] "https://api.github.com/repos/$($script:ReleaseRepository)/releases?per_page=100" "The list of releases was read from the wrong address."
    Assert-True (Get-UpdateStatus).checking "A running check was not reported."
    $pending.SetResult((New-HttpAnswer -Text "[]"))
    $status = Get-UpdateStatus
    Assert-True ((-not $status.checking) -and $status.checkedAt -and ($null -eq $status.error)) "A finished check was not reported."

    # The newest one counts, whatever the order, and only when it is public.
    $status = Invoke-Check -Releases @(
        (New-Release -Tag "v9.2.0"),
        (New-Release -Tag "data-2099.1.31" -Digest $someDigest),
        (New-Release -Tag "v9.10.0"),
        (New-Release -Tag "data-2099.01.31.2" -Digest $someDigest),
        (New-Release -Tag "v9.9.0"),
        (New-Release -Tag "v9.11.0" -Draft),
        (New-Release -Tag "v9.12.0" -Prerelease),
        (New-Release -Tag "v9.13.0-beta"),
        (New-Release -Tag "data-2099.12.1" -Digest $someDigest -Draft),
        (New-Release -Tag "data-nightly" -Digest $someDigest)
    )
    Assert-Equal $status.program.version "9.10.0" "The wrong program version was chosen."
    Assert-Equal $status.program.url "https://github.com/$($script:ReleaseRepository)/releases/tag/v9.10.0" "The link to the new version is wrong."
    Assert-Equal $status.itemIndex.version "2099.01.31.2" "The wrong item index was chosen."

    # A failed check says why and keeps what is known.
    foreach ($case in @(@(404, "releases_not_found"), @(403, "releases_rate_limited"), @(429, "releases_rate_limited"), @(500, "releases_unreachable"))) {
        Set-Answer -Text "{}" -Status $case[0]
        Start-ReleaseCheck
        $status = Get-UpdateStatus
        Assert-Equal $status.error.code $case[1] "HTTP $($case[0]) was reported wrongly."
        Assert-Equal $status.program.version "9.10.0" "A failed check forgot a known version."
    }
    $broken = New-Object 'Threading.Tasks.TaskCompletionSource[Net.Http.HttpResponseMessage]'
    $broken.SetException((New-Object Net.Http.HttpRequestException -ArgumentList "offline"))
    $script:Answer = $broken.Task
    Start-ReleaseCheck
    Assert-Equal (Get-UpdateStatus).error.code "releases_unreachable" "A missing connection was not reported."

    # Nothing to do: the same versions, older ones, or an index without its checksum.
    $status = Invoke-Check -Releases @(
        (New-Release -Tag "v$($script:ServiceVersion)"),
        (New-Release -Tag "v1.0.0"),
        (New-Release -Tag "data-$($bundled.Version)" -Digest $someDigest)
    )
    Assert-True (($null -eq $status.program) -and ($null -eq $status.itemIndex) -and ($null -eq $status.error)) "The current versions were offered as updates."
    $status = Invoke-Check -Releases @((New-Release -Tag "data-2099.1.1"))
    Assert-True ($null -eq $status.itemIndex) "A release without an index was offered."
    $status = Invoke-Check -Releases @((New-Release -Tag "data-2099.1.1" -Digest $someDigest -Asset "other.json"))
    Assert-True ($null -eq $status.itemIndex) "Another file was taken for the index."

    # --- Installing an item index ---------------------------------------------
    [void](Assert-PublicError -Code "item_index_current" -Message "An update without a newer index did not stop." -Action { Update-ItemIndex })

    $legacy = Get-Content -LiteralPath (Join-Path $PSScriptRoot "fixtures\uigf-v4.2-empty-hk4e-item-id.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $unknownName = [string]$legacy.hk4e[0].list[2].name
    $archive = ConvertTo-NormalizedArchive -Document $legacy
    [void](Repair-GenshinItemIds -Archive $archive)
    Save-Archive -Archive $archive
    $bundledNames = (Get-GenshinItemMap).Count
    $good = New-IndexText -Version "2099.1.1" -GenshinName $unknownName

    # Nothing that is broken in any way replaces a working index.
    $small = '{"schemaVersion":1,"version":"2099.1.1","games":{"hk4e":[],"hkrpg":[],"nap":[]},"genshinNames":[["99999999",["A"]]]}'
    $ambiguous = $good.Replace('["99999999",["', '["99999999",["Alyosha","')
    foreach ($case in @(
        @("a failed download", $good, 503, (Get-Digest $good)),
        @("a changed file", "$good ", 200, (Get-Digest $good)),
        @("no JSON", "not json", 200, (Get-Digest "not json")),
        @("another version", (New-IndexText -Version "2099.1.2"), 200, (Get-Digest (New-IndexText -Version "2099.1.2"))),
        @("a nearly empty index", $small, 200, (Get-Digest $small)),
        @("a name with two ids", $ambiguous, 200, (Get-Digest $ambiguous))
    )) {
        [void](Invoke-Check -Releases @((New-Release -Tag "data-2099.1.1" -Digest $case[3])))
        Set-Answer -Text $case[1] -Status $case[2]
        [void](Assert-PublicError -Code "item_index_update_failed" -Message "Accepted: $($case[0])." -Action { Update-ItemIndex })
        Assert-Equal @(Get-ChildItem -LiteralPath $script:DataRoot -Filter "item-index*").Count 0 "Left on the disk: $($case[0])."
        Assert-Equal (Get-GenshinItemMap).Count $bundledNames "The working index changed after $($case[0])."
    }

    [void](Invoke-Check -Releases @((New-Release -Tag "data-2099.1.1" -Digest (Get-Digest $good))))
    Set-Answer -Text $good
    $update = Update-ItemIndex
    Assert-Equal $script:Requests[$script:Requests.Count - 1] "https://github.com/$($script:ReleaseRepository)/releases/download/data-2099.1.1/item-index.json" "The index was read from the wrong address."
    Assert-Equal "$($update.version)/$($update.added)/$($update.unresolved)" "2099.1.1/1/0" "The result of the update is wrong."
    Assert-Equal @((Read-Archive).hk4e | ForEach-Object { $_.list } | Where-Object name -eq $unknownName)[0].item_id "99999999" "A stored record did not get its id."
    Assert-True ($null -eq (Get-UpdateStatus).itemIndex) "An installed index is still offered."
    Assert-Equal (Get-GenshinItemId -Name "Alyosha") "10000148" "Known items were lost."

    # A record that holds only an id gets its name and rarity, although nothing
    # else in the archive changed since it was saved.
    $sparse = New-EmptyArchive
    $sparse.hkrpg = @([pscustomobject]@{ uid = "800000001"; timezone = 8; lang = "zh-tw"; list = @([pscustomobject]@{
        id = "1736000000000020001"; time = "2026-08-01 12:00:00"; gacha_type = "11"; gacha_id = "2001"; item_id = "99999998"
    }) })
    Save-Archive -Archive (ConvertTo-NormalizedArchive -Document $sparse)
    Assert-True (Test-Path -LiteralPath $script:ArchiveSealPath) "The archive was not sealed, so this proves nothing."
    $next = New-IndexText -Version "2099.1.1.2" -GenshinName $unknownName -StarRailId "99999998"
    [void](Invoke-Check -Releases @((New-Release -Tag "data-2099.1.1.2" -Digest (Get-Digest $next))))
    Set-Answer -Text $next
    Assert-Equal (Update-ItemIndex).version "2099.1.1.2" "A second index on the same day was not installed."
    $record = (Read-Archive).hkrpg[0].list[0]
    Assert-Equal "$($record.name)/$($record.rank_type)" "Newcomer/5" "A record without a name was not completed."

    # The index survives a restart, unless it is damaged or the program is newer.
    $script:ItemIndex = $null
    Assert-Equal (Get-ItemIndex).Version "2099.1.1.2" "The installed index was not loaded again."
    foreach ($text in @("{", (New-IndexText -Version "2020.1.1"))) {
        [IO.File]::WriteAllText($script:ItemIndexUpdatePath, $text)
        $script:ItemIndex = $null
        Assert-Equal (Get-ItemIndex).Version $bundled.Version "A damaged or old index was used."
    }

    # --- Pictures -------------------------------------------------------------
    Remove-Item -LiteralPath $script:ItemIndexUpdatePath -Force
    $script:ItemIndex = $null
    $script:ItemImages = $null
    $bundledCount = (Get-ItemImages).Count
    Assert-True ($bundledCount -gt 800) "The package holds only $bundledCount pictures."
    Assert-True ((Get-Picture "hk4e|10000089") -match '^.{4}ftypavif') "A bundled picture could not be read."
    Assert-Equal (Get-Picture "hk4e|99999999") "none" "An unknown item has a picture."

    $index = New-IndexText -Version "2099.2.1"
    $pack = New-ImagePack -Pictures @{ "hk4e/99999999.webp" = "new picture"; "hk4e/10000089.avif" = "better picture" }
    $few = New-ImagePack -Empty -Pictures @{ "hk4e/10000089.avif" = "only one" }
    $noZip = [Text.Encoding]::ASCII.GetBytes("no zip file")

    # Without good pictures the index does not change either, so that the same
    # update can be tried again.
    foreach ($case in @(
        @("a failed download", $pack, 503, (Get-Digest $pack)),
        @("changed pictures", $noZip, 200, (Get-Digest $pack)),
        @("something else than a ZIP file", $noZip, 200, (Get-Digest $noZip)),
        @("a nearly empty pack", $few, 200, (Get-Digest $few))
    )) {
        [void](Invoke-Check -Releases @((New-Release -Tag "data-2099.2.1" -Digest (Get-Digest $index) -ImageDigest $case[3])))
        Set-Answer -Text $index
        Set-ImageAnswer -Bytes $case[1] -Status $case[2]
        [void](Assert-PublicError -Code "item_index_update_failed" -Message "Accepted: $($case[0])." -Action { Update-ItemIndex })
        Assert-Equal @(Get-ChildItem -LiteralPath $script:DataRoot -Filter "item-*").Count 0 "Left on the disk: $($case[0])."
        Assert-Equal "$((Get-ItemIndex).Version)/$((Get-ItemImages).Count)" "$($bundled.Version)/$bundledCount" "Something changed after $($case[0])."
    }

    [void](Invoke-Check -Releases @((New-Release -Tag "data-2099.2.1" -Digest (Get-Digest $index) -ImageDigest (Get-Digest $pack))))
    Set-Answer -Text $index
    Set-ImageAnswer -Bytes $pack
    $update = Update-ItemIndex
    Assert-Equal $script:Requests[$script:Requests.Count - 1] "https://github.com/$($script:ReleaseRepository)/releases/download/data-2099.2.1/item-images.zip" "The pictures were read from the wrong address."
    Assert-Equal "$($update.version)/$($update.images)" "2099.2.1/1" "The new picture was not counted."
    Assert-Equal "$(Get-Picture "hk4e|99999999")/$(Get-Picture "hk4e|10000089")" "new picture/better picture" "The new pictures are not in use."
    Assert-Equal @(Get-ChildItem -LiteralPath $script:DataRoot -Filter "item-*").Count 2 "Temporary files were left behind."
    $script:ItemImages = $null
    Assert-Equal (Get-Picture "hk4e|99999999") "new picture" "The pictures were lost with a restart."

    # A release that has no pictures of its own keeps the ones in use.
    $index = New-IndexText -Version "2099.2.2"
    [void](Invoke-Check -Releases @((New-Release -Tag "data-2099.2.2" -Digest (Get-Digest $index))))
    Set-Answer -Text $index
    Assert-Equal "$((Update-ItemIndex).images)/$(Get-Picture "hk4e|99999999")" "0/new picture" "An index without pictures removed the ones in use."

    # Damaged pictures are replaced by those of the package, or simply left out.
    [IO.File]::WriteAllText($script:ItemImageUpdatePath, "damaged")
    $script:ItemImages = $null
    Assert-Equal "$((Get-ItemImages).Count)/$(Get-Picture "hk4e|99999999")" "$bundledCount/none" "Damaged pictures were used."
    Move-Item -LiteralPath $script:ItemImagePath -Destination "$($script:ItemImagePath).away"
    $script:ItemImages = $null
    Assert-Equal (Get-ItemImages).Count 0 "Missing pictures were not accepted."
    Move-Item -LiteralPath "$($script:ItemImagePath).away" -Destination $script:ItemImagePath

    # A newer program brings newer pictures, so the download is not kept.
    [IO.File]::WriteAllBytes($script:ItemImageUpdatePath, $pack)
    [IO.File]::WriteAllText($script:ItemIndexUpdatePath, (New-IndexText -Version "2020.1.1"))
    $script:ItemIndex = $null
    $script:ItemImages = $null
    Assert-Equal (Get-Picture "hk4e|99999999") "none" "Pictures of an old download were used."
    Assert-True (-not (Test-Path -LiteralPath $script:ItemImageUpdatePath)) "Pictures that are no longer in use were kept."
} finally {
    Remove-ServiceFixture -Path $fixtureRoot
}

Write-Output "update regression: background check, newest release, failures, checksum and content of an index and its pictures, repaired records, restart, and damaged files passed"
