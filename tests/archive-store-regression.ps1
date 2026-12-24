#requires -Version 5.1

[CmdletBinding()]
param()

# The player's records are the one thing that cannot be downloaded again.

. (Join-Path $PSScriptRoot "service-fixture.ps1")
$fixtureRoot = New-ServiceFixture -Name "archive-store"
. (Join-Path $fixtureRoot "local\StarDustArchive.ps1")

function Get-Backups {
    $folder = Join-Path $script:DataRoot "backups"
    if (-not (Test-Path -LiteralPath $folder)) { return @() }
    return @(Get-ChildItem -LiteralPath $folder -File)
}

try {
    Initialize-ArchiveStore
    Assert-Equal (Get-ArchiveStatusStatistics).records 0 "A new archive is not empty."
    Assert-Equal @(Get-Backups).Count 0 "An empty archive was backed up."

    # An archive from an older version: indented, unsorted, one record twice.
    $older = Get-Content -LiteralPath (Join-Path $PSScriptRoot "fixtures\uigf-v4.2-multi-account.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $older.info.export_app_version = "1.1.1"
    $records = @($older.hk4e | ForEach-Object { $_.list }).Count
    $older.hk4e[0].list = @($older.hk4e[0].list[-1]) + @($older.hk4e[0].list)
    $olderText = $older | ConvertTo-Json -Depth 32
    [IO.File]::WriteAllText($script:ArchivePath, $olderText, $script:Utf8NoBom)

    $migrated = Read-Archive
    $updatedAt = $migrated.info.export_timestamp
    Assert-Equal @($migrated.hk4e | ForEach-Object { $_.list }).Count $records "Upgrading lost or duplicated records."
    $backups = @(Get-Backups)
    Assert-Equal $backups.Count 1 "The older file was not backed up exactly once."
    Assert-Equal ([IO.File]::ReadAllText($backups[0].FullName)) $olderText "The backup is not the untouched older file."
    $times = @($migrated.hk4e[0].list | ForEach-Object { "$($_.time)|$($_.id)" })
    Assert-Equal ($times -join ",") (@($times | Sort-Object) -join ",") "Records are not stored in time order."

    # --- Imports ----------------------------------------------------------------
    function New-Archive {
        param([string]$Uid, [int[]]$Ids, [string]$Name = "Alyosha", [string]$Game = "hk4e")
        $archive = New-EmptyArchive
        $archive.$Game = @([pscustomobject]@{ uid = $Uid; timezone = 8; lang = "zh-tw"; list = @($Ids | ForEach-Object {
            [pscustomobject]@{ id = [string](1790000000000000000 + $_); item_id = "10000148"; name = $Name; item_type = "Character"; rank_type = "5"; count = "1"
                time = [DateTime]::new(2026, 12, 1).AddMinutes($_).ToString("yyyy-MM-dd HH:mm:ss"); gacha_type = "301"; uigf_gacha_type = "301"; gacha_id = "2001" }
        }) })
        return $archive
    }
    function Get-ImportBackups { return @(Get-Backups | Where-Object { $_.Name -like "archive.before-import-*" }) }

    $beforeImport = [IO.File]::ReadAllText($script:ArchivePath)
    $import = Import-ArchiveDocument -Document (New-Archive -Uid "700000001" -Ids 1, 2)
    Assert-Equal $import.added 2 "An import did not add its records."
    Assert-Equal @(Get-ImportBackups).Count 1 "An import, which cannot be undone, made no backup."
    Assert-Equal ([IO.File]::ReadAllText(@(Get-ImportBackups)[0].FullName)) $beforeImport "The backup does not hold the state before the import."
    foreach ($number in 1..12) { [IO.File]::WriteAllText((Join-Path $script:DataRoot ("backups\archive.before-import-20200101-0000{0:d2}-x.json" -f $number)), "old") }
    [void](Import-ArchiveDocument -Document (New-Archive -Uid "700000001" -Ids 3))
    Assert-Equal @(Get-ImportBackups).Count 10 "Old import backups pile up."
    Assert-Equal @(Get-ImportBackups | Where-Object { [IO.File]::ReadAllText($_.FullName) -ne "old" }).Count 2 "The newest import backups were removed."
    Assert-Equal @(Get-Backups | Where-Object { $_.Name -like "archive.before-v*" }).Count 1 "The upgrade backup was removed."

    # --- Records left behind in the folders of older versions ---------------------
    [void](Assert-PublicError -Code "previous_archive_not_found" -Message "A missing older version was not reported." -Action { Import-PreviousArchives })
    $releases = Split-Path -Parent (Split-Path -Parent $fixtureRoot)
    $folders = @(
        @("v1", "v1\app\local\data", (New-Archive -Uid "700000001" -Ids 1, 4 -Name "Old copy"), -30),
        @("v2", "v2\app\local\data", (New-Archive -Uid "700000001" -Ids 4 -Name "Newer copy"), -10),
        @("v3", "current\unpacked twice\local\data", (New-Archive -Uid "800000001" -Ids 5 -Game "hkrpg"), -20)
    )
    $folders[1][2].hk4e[0].lang = "en-us"
    $folders[1][2].hk4e[0].timezone = -5
    $originals = @{}
    foreach ($folder in $folders) {
        $path = Join-Path $releases "$($folder[1])\archive.json"
        [void](New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force)
        [IO.File]::WriteAllText($path, ($folder[2] | ConvertTo-Json -Depth 8), $script:Utf8NoBom)
        (Get-Item -LiteralPath $path).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays($folder[3])
        $originals[$path] = [IO.File]::ReadAllText($path)
    }
    $broken = Join-Path $releases "v0\app\local\data"
    [void](New-Item -ItemType Directory -Path $broken -Force)
    [IO.File]::WriteAllText((Join-Path $broken "archive.json"), "{")

    $previous = Import-PreviousArchives
    Assert-Equal "$($previous.added)/$($previous.folders)" "2/2" "Older folders were not merged correctly."
    $names = @{}
    foreach ($record in @((Read-Archive).hk4e | Where-Object { $_.uid -eq "700000001" })[0].list) { $names[$record.id] = $record.name }
    Assert-Equal $names["1790000000000000001"] "Alyosha" "An older copy replaced a record of this archive."
    Assert-Equal $names["1790000000000000004"] "Newer copy" "The oldest copy won over a newer one."
    Assert-Equal @((Read-Archive).hkrpg | Where-Object { $_.uid -eq "800000001" }).Count 1 "An account that only an older version knows was not brought in."
    $known = @((Read-Archive).hk4e | Where-Object { $_.uid -eq "700000001" })[0]
    Assert-Equal "$($known.lang)/$($known.timezone)" "zh-tw/8" "An older folder changed the settings of a known account."
    foreach ($path in $originals.Keys) { Assert-Equal ([IO.File]::ReadAllText($path)) $originals[$path] "An older folder was changed." }
    Assert-Equal (Import-PreviousArchives).added 0 "A second run added records again."

    # The page shows this as the last update, so neither a start nor an upgrade
    # may change it.
    Assert-Equal $updatedAt $older.info.export_timestamp "An upgrade changed the time of the last update."

    # Reading again uses the cache; a file changed by hand is noticed.
    $migrated = Read-Archive
    Assert-True ([object]::ReferenceEquals((Read-Archive), $script:ArchiveCache.Archive)) "An unchanged archive was read again."
    $script:ArchiveCache = $null
    [void](Read-Archive)
    Assert-Equal @(Get-Backups | Where-Object { $_.Name -like "archive.before-v*" }).Count 1 "Every start made another backup."
    Assert-Equal ((Get-ArchiveJson | ConvertFrom-Json).hk4e.Count) @($migrated.hk4e).Count "The JSON sent to the page is incomplete."
    Start-Sleep -Milliseconds 20
    [IO.File]::WriteAllText($script:ArchivePath, (New-EmptyArchive | ConvertTo-Json -Depth 8), $script:Utf8NoBom)
    Assert-Equal @((Read-Archive).hk4e).Count 0 "A file replaced by hand was not noticed."

    # A file this version saved itself is not checked again at the next start.
    # Anything else is: another byte, another version, or records without ids.
    Save-Archive -Archive $migrated
    $saved = [IO.File]::ReadAllText($script:ArchivePath)
    $normalize = ${function:ConvertTo-NormalizedArchive}
    function ConvertTo-NormalizedArchive { throw "checked" }
    function Test-FullCheck {
        $script:ArchiveCache = $null
        try { [void](Read-Archive); return $false } catch { if ("$_" -ne "checked") { throw }; return $true }
    }
    Assert-True (-not (Test-FullCheck)) "An unchanged archive was checked again."
    Assert-Equal (Get-ArchiveJson) $saved "The trusted file is not what the page receives."
    [IO.File]::WriteAllText($script:ArchivePath, $saved.Replace("2026-", "2025-"), $script:Utf8NoBom)
    Assert-True (Test-FullCheck) "An edited archive was trusted."
    [IO.File]::WriteAllText($script:ArchivePath, $saved, $script:Utf8NoBom)
    Assert-True (-not (Test-FullCheck)) "The restored archive was not trusted."
    $script:ServiceVersion = "9.9.9"
    Assert-True (Test-FullCheck) "Another version trusted the archive."
    $script:ServiceVersion = [string]($saved | ConvertFrom-Json).info.export_app_version
    ${function:ConvertTo-NormalizedArchive} = $normalize
    foreach ($case in @(@($saved, $true), @($saved.Replace('"info":', ' "info":'), $false))) {
        [IO.File]::Delete($script:ArchiveSealPath)
        [IO.File]::WriteAllText($script:ArchivePath, $case[0], $script:Utf8NoBom)
        $script:ArchiveCache = $null
        [void](Read-Archive)
        Assert-Equal (Test-Path -LiteralPath $script:ArchiveSealPath) $case[1] "Only a file that is exactly what this version would write may be trusted."
    }
    [IO.File]::WriteAllText($script:ArchivePath, $saved, $script:Utf8NoBom)
    $script:ArchiveCache = $null
    $incomplete = Read-Archive | ConvertTo-Json -Depth 32 | ConvertFrom-Json
    $incomplete.hk4e[0].list[0].item_id = ""
    Save-Archive -Archive $incomplete
    Assert-True (-not (Test-Path -LiteralPath $script:ArchiveSealPath)) "Records without ids would never be looked up again."

    # Replacing the file must be atomic. Move-Item is only the fallback, and up
    # to v1.1.1 it was the only path that ever ran.
    $moves = 0
    function Move-Item { $script:moves++; throw "The archive was not replaced atomically." }
    $script:moves = 0
    Save-Archive -Archive $migrated
    Assert-Equal $script:moves 0 "The archive was not replaced atomically."
    Remove-Item -Path Function:Move-Item
    [IO.File]::SetAttributes($script:ArchivePath, [IO.FileAttributes]::ReadOnly)
    foreach ($round in 1..3) {
        $before = [IO.File]::ReadAllText($script:ArchivePath)
        Save-Archive -Archive $migrated
        Assert-Equal ([IO.File]::ReadAllText($script:PreviousArchivePath)) $before "A read-only archive was not kept as the version before."
    }

    # Virus scanners and cloud clients hold new files for a moment.
    $before = [IO.File]::ReadAllText($script:ArchivePath)
    foreach ($release in 3, 99) {
        $script:waits = 0
        $script:lock = [IO.File]::Open($script:ArchivePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        function Start-Sleep { $script:waits++; if ($script:waits -eq $release) { $script:lock.Dispose() } }
        try {
            if ($release -eq 3) {
                Save-Archive -Archive $migrated
                Assert-Equal $script:waits 3 "Saving did not wait for the other program."
            } else {
                [void](Assert-PublicError -Code "archive_unwritable" -Message "A locked archive was not reported." -Action { Save-Archive -Archive (New-Archive -Uid "700000001" -Ids 1) })
            }
        } finally {
            $script:lock.Dispose()
            Remove-Item -Path Function:Start-Sleep
        }
        if ($release -eq 3) { $before = [IO.File]::ReadAllText($script:ArchivePath) }
        Assert-Equal ([IO.File]::ReadAllText($script:ArchivePath)) $before "A failed save changed the archive."
    }
    Assert-Equal @(Get-ChildItem -LiteralPath $script:DataRoot -Filter "*.tmp").Count 0 "A temporary file was left behind."

    # --- Damaged files -------------------------------------------------------------
    # Every save keeps the version before it, so a damaged file costs one sync.
    function Set-ArchiveText {
        param([AllowEmptyString()][string]$Text)
        [IO.File]::WriteAllText($script:ArchivePath, $Text, $script:Utf8NoBom)
        $script:ArchiveCache = $null
        $script:ArchiveRecovery = $null
    }
    function Get-Damaged { return @(Get-Backups | Where-Object { $_.Name -like "archive.damaged-*" }) }
    function Get-RecordCount { return (Get-ArchiveStatistics -Archive (Read-Archive)).records }
    Save-Archive -Archive (New-Archive -Uid "700000001" -Ids 1, 2)
    $kept = [IO.File]::ReadAllText($script:ArchivePath) -replace '"export_timestamp":"\d+"', '"export_timestamp":"1700000000"'
    Set-ArchiveText $kept
    Save-Archive -Archive (New-Archive -Uid "700000001" -Ids 1, 2, 3)
    Assert-Equal ([IO.File]::ReadAllText($script:PreviousArchivePath)) $kept "Saving did not keep the version before."
    $cut = [IO.File]::ReadAllText($script:ArchivePath).Substring(0, 300)
    Set-ArchiveText $cut
    Assert-Equal (Get-RecordCount) 2 "A damaged archive was not replaced by the version before."
    Assert-Equal @(Get-Damaged).Count 1 "The damaged file was not kept."
    Assert-Equal ([IO.File]::ReadAllText(@(Get-Damaged)[0].FullName)) $cut "The damaged file was changed."
    Assert-Equal $script:ArchiveRecovery.records 2 "The page is not told about the recovery."
    Assert-Equal $script:ArchiveRecovery.savedAt "1700000000" "The page is told a wrong time."
    Assert-Equal (Read-Archive).info.export_timestamp "1700000000" "A recovery changed the time of the last update."
    Assert-Equal ([IO.File]::ReadAllText($script:PreviousArchivePath)) $kept "The damaged file became the version before."
    Assert-True ($script:ArchiveRecovery.damagedFile.EndsWith(@(Get-Damaged)[0].Name)) "The page is told a wrong file."

    # A power cut leaves zeros or nothing; the copy before may be damaged as well.
    foreach ($text in @([string]::new([char]0, 5000), "", '{"info":{}}', '[1]', '{"info":{"version":"v4.2"},"hk4e":[{"uid":"1","list":[{"id":"1"}]}]}')) {
        [IO.File]::WriteAllText($script:PreviousArchivePath, $text, $script:Utf8NoBom)
        Set-ArchiveText $text
        Assert-True ((Get-RecordCount) -gt 0) "The newest backup did not take over."
        Assert-True ([bool](Test-Path -LiteralPath $script:ArchivePath)) "No archive was written after a recovery."
    }
    Get-ChildItem -LiteralPath (Join-Path $script:DataRoot "backups") -Filter "archive.before-*" | Remove-Item
    Set-ArchiveText "{"
    [IO.File]::Delete($script:PreviousArchivePath)
    Assert-Equal (Get-RecordCount) 0 "Without any copy the archive must start empty."
    Assert-Equal $script:ArchiveRecovery.records 0 "The page is not told that nothing could be restored."
    Assert-Equal @(Get-Damaged).Count 7 "A damaged file is missing."

    # A crash between the two steps of a save leaves only the version before.
    foreach ($case in @(@($kept, 2), @((New-EmptyArchive | ConvertTo-Json -Depth 8), 0))) {
        Set-ArchiveText "{"
        [IO.File]::Delete($script:ArchivePath)
        [IO.File]::WriteAllText($script:PreviousArchivePath, $case[0], $script:Utf8NoBom)
        Assert-Equal (Get-RecordCount) $case[1] "A missing archive was not replaced by the version before."
        Assert-Equal ([bool]$script:ArchiveRecovery) ($case[1] -gt 0) "The page is told about a recovery only if there was one."
        if ($case[1] -gt 0) { Assert-Equal $script:ArchiveRecovery.damagedFile "" "A missing file was called damaged." }
        Assert-True (Test-Path -LiteralPath $script:ArchivePath) "No archive was written."
    }

    # Setting data aside is right for damaged content only.
    $newer = '{"info":{"version":"v5.0"},"hk4e":[]}'
    Set-ArchiveText $newer
    [void](Assert-PublicError -Code "unsupported_uigf" -Message "A file from a newer version was accepted." -Action { Read-Archive })
    Assert-Equal ([IO.File]::ReadAllText($script:ArchivePath)) $newer "A file from a newer version was set aside."
    Set-ArchiveText $kept
    $lock = [IO.File]::Open($script:ArchivePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try {
        [void](Assert-PublicError -Code "archive_unreadable" -Message "A locked file was not reported." -Action { Read-Archive })
    } finally {
        $lock.Dispose()
    }
    [IO.File]::Delete($script:ArchiveSealPath)
    $normalize = ${function:ConvertTo-NormalizedArchive}
    function ConvertTo-NormalizedArchive { throw "a mistake in the program" }
    try { [void](Read-Archive); throw "no error" } catch { Assert-Equal "$_" "a mistake in the program" "A mistake in the program was taken for a damaged file." }
    ${function:ConvertTo-NormalizedArchive} = $normalize
    function ConvertFrom-Json { throw (New-Object OutOfMemoryException) }
    try { [void](Read-Archive); throw "no error" } catch { Assert-True ($_.Exception -is [OutOfMemoryException]) "Too little memory was taken for a damaged file." }
    Remove-Item -Path Function:ConvertFrom-Json
    Assert-Equal ([IO.File]::ReadAllText($script:ArchivePath)) $kept "A readable file was set aside."
    Assert-Equal (Get-RecordCount) 2 "The archive does not load again."
    Assert-Equal @(Get-Damaged).Count 7 "A readable file was treated as damaged."
} finally {
    Remove-ServiceFixture -Path $fixtureRoot
}

Write-Output "archive store regression: one untouched backup per upgrade, lossless migration, import backups, records of older versions, cache, trusted files, atomic replacement, locked files, and recovery from damaged or missing files passed"
