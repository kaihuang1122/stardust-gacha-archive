#requires -Version 5.1

[CmdletBinding()]
param(
    [switch]$NoBrowser
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$script:ServiceName = "StarDustArchive"
$script:ServiceVersion = "1.1.1"
$script:UigfVersion = "v4.2"
$script:BindAddress = "127.0.0.1"
$script:Port = 27183
$script:Prefix = "http://$($script:BindAddress):$($script:Port)/"
$script:StartedAt = [DateTime]::UtcNow
$script:Running = $true
$script:MaxArchiveBytes = 100MB
$script:MaxImportBytes = 100MB
$script:MaxSyncBodyBytes = 64KB
$script:MaxClientDiagnosticBytes = 8KB
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false
$script:Utf8WithBom = New-Object System.Text.UTF8Encoding -ArgumentList $true

$script:ScriptRoot = [IO.Path]::GetFullPath((Split-Path -Parent $MyInvocation.MyCommand.Path))
$script:ProjectRoot = [IO.Path]::GetFullPath((Join-Path $script:ScriptRoot ".."))
$script:StaticRoot = [IO.Path]::GetFullPath((Join-Path $script:ProjectRoot "release\app"))
$script:DataRoot = [IO.Path]::GetFullPath((Join-Path $script:ScriptRoot "data"))
$script:ArchivePath = [IO.Path]::GetFullPath((Join-Path $script:DataRoot "archive.json"))
$script:GenshinItemMapPath = [IO.Path]::GetFullPath((Join-Path $script:ScriptRoot "metadata\genshin-item-map.json"))
$script:LogRoot = [IO.Path]::GetFullPath((Join-Path $script:DataRoot "logs"))
$script:LogPath = [IO.Path]::GetFullPath((Join-Path $script:LogRoot "service.jsonl"))
$script:MaxLogBytes = 2MB
$script:MaxLogFiles = 5
$script:LogHealthy = $true
$script:LogWarningShown = $false
$script:LastLogEventAt = $null
$script:LastSyncAt = $null
$script:LastErrorCode = ""
$script:LastDiagnosticId = ""
$script:SessionId = [Guid]::NewGuid().ToString("N").Substring(0, 12)
$script:GenshinItemMap = $null
$script:RepairWarningLogged = $false
$script:ArchiveStatisticsCache = $null

function New-DiagnosticId {
    return [Guid]::NewGuid().ToString("N").Substring(0, 12)
}

function ConvertTo-SafeLogText {
    param(
        $Value,
        [int]$MaximumLength = 768
    )

    if ($null -eq $Value) { return "" }
    $text = [string]$Value
    # Never keep a captured URL or query in diagnostics. This also covers
    # authkey%3D and escaped query variants because the complete URL is removed.
    $text = [regex]::Replace($text, '(?i)https?://[^\s"''<>]+', '<url-redacted>')
    $text = [regex]::Replace(
        $text,
        '(?i)\b(authkey|authorization|cookie|ltoken|stoken|token|secret)\b["'']?\s*(?:=|:|%3d|\\u003d)\s*(?:"[^"]*"|''[^'']*''|[^\s,;]+)',
        '$1=<redacted>'
    )

    foreach ($replacement in @(
        @($script:ProjectRoot, '<APP_ROOT>'),
        @([Environment]::GetEnvironmentVariable("USERPROFILE", "Process"), '<USERPROFILE>')
    )) {
        $source = [string]$replacement[0]
        if (-not [string]::IsNullOrWhiteSpace($source)) {
            $text = [regex]::Replace($text, [regex]::Escape($source), [string]$replacement[1], [Text.RegularExpressions.RegexOptions]::IgnoreCase)
        }
    }

    $text = [regex]::Replace($text, '[\x00-\x1F]+', ' ').Trim()
    if ($text.Length -gt $MaximumLength) {
        $text = $text.Substring(0, $MaximumLength) + "…"
    }
    return $text
}

function ConvertTo-SafeLogDetails {
    param([System.Collections.IDictionary]$Details)

    $safe = [ordered]@{}
    if ($null -eq $Details) { return $safe }
    foreach ($keyValue in $Details.Keys) {
        $key = [string]$keyValue
        if ($key -match '(?i)(url|uri|query|body|header|auth|cookie|token|secret|uid)') {
            $safe[$key] = "<blocked>"
            continue
        }
        $value = $Details[$keyValue]
        if (($value -is [bool]) -or ($value -is [byte]) -or ($value -is [int16]) -or
            ($value -is [int32]) -or ($value -is [int64]) -or ($value -is [single]) -or
            ($value -is [double]) -or ($value -is [decimal])) {
            $safe[$key] = $value
        } else {
            $safe[$key] = ConvertTo-SafeLogText -Value $value
        }
    }
    return $safe
}

function Test-SafeLogPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    try {
        $fullPath = [IO.Path]::GetFullPath($Path)
        $parent = [IO.Path]::GetFullPath((Split-Path -Parent $fullPath))
        return [string]::Equals($parent.TrimEnd('\', '/'), $script:LogRoot.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Rotate-RunLogIfNeeded {
    if (-not (Test-Path -LiteralPath $script:LogPath -PathType Leaf)) { return }
    if ((Get-Item -LiteralPath $script:LogPath).Length -lt $script:MaxLogBytes) { return }

    for ($index = $script:MaxLogFiles - 1; $index -ge 1; $index--) {
        $source = if ($index -eq 1) { $script:LogPath } else { "$($script:LogPath).$($index - 1)" }
        $target = "$($script:LogPath).$index"
        if ((-not (Test-SafeLogPath -Path $source)) -or (-not (Test-SafeLogPath -Path $target))) {
            throw "Unsafe diagnostic log rotation path."
        }
        if (Test-Path -LiteralPath $target -PathType Leaf) {
            Remove-Item -LiteralPath $target -Force
        }
        if (Test-Path -LiteralPath $source -PathType Leaf) {
            Move-Item -LiteralPath $source -Destination $target
        }
    }
}

function Write-RunLog {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("Debug", "Info", "Warning", "Error")][string]$Level,
        [Parameter(Mandatory = $true)][string]$Event,
        [string]$DiagnosticId = "",
        [string]$Game = "",
        [string]$Code = "",
        [string]$Message = "",
        [System.Collections.IDictionary]$Details
    )

    if (-not $script:LogHealthy) { return }
    try {
        if (-not (Test-Path -LiteralPath $script:LogRoot -PathType Container)) {
            New-Item -ItemType Directory -Path $script:LogRoot -Force | Out-Null
        }
        Rotate-RunLogIfNeeded
        $now = [DateTime]::UtcNow
        $entry = [ordered]@{
            ts = $now.ToString("o")
            level = $Level
            event = ConvertTo-SafeLogText -Value $Event -MaximumLength 96
            sessionId = $script:SessionId
        }
        if (-not [string]::IsNullOrWhiteSpace($DiagnosticId)) { $entry["diagnosticId"] = ConvertTo-SafeLogText -Value $DiagnosticId -MaximumLength 32 }
        if (-not [string]::IsNullOrWhiteSpace($Game)) { $entry["game"] = ConvertTo-SafeLogText -Value $Game -MaximumLength 16 }
        if (-not [string]::IsNullOrWhiteSpace($Code)) { $entry["code"] = ConvertTo-SafeLogText -Value $Code -MaximumLength 96 }
        if (-not [string]::IsNullOrWhiteSpace($Message)) { $entry["message"] = ConvertTo-SafeLogText -Value $Message }
        $safeDetails = ConvertTo-SafeLogDetails -Details $Details
        foreach ($detailKey in $safeDetails.Keys) { $entry[[string]$detailKey] = $safeDetails[$detailKey] }
        $line = ([pscustomobject]$entry | ConvertTo-Json -Compress -Depth 4) + "`r`n"
        if ($line.Length -gt 16384) { throw "Diagnostic event exceeded the safe line limit." }
        [IO.File]::AppendAllText($script:LogPath, $line, $script:Utf8NoBom)
        $script:LastLogEventAt = $now
    } catch {
        $script:LogHealthy = $false
        if (-not $script:LogWarningShown) {
            $script:LogWarningShown = $true
            Write-Warning "診斷日誌無法寫入；服務會繼續運作。"
        }
    }
}

function Get-DiagnosticLogBytes {
    $builder = New-Object Text.StringBuilder
    for ($index = $script:MaxLogFiles - 1; $index -ge 0; $index--) {
        $path = if ($index -eq 0) { $script:LogPath } else { "$($script:LogPath).$index" }
        if ((Test-SafeLogPath -Path $path) -and (Test-Path -LiteralPath $path -PathType Leaf)) {
            try {
                [void]$builder.Append([IO.File]::ReadAllText($path, $script:Utf8NoBom))
            } catch {
                # A concurrently rotating file can disappear between checks.
            }
        }
    }
    return ,([byte[]]$script:Utf8NoBom.GetBytes($builder.ToString()))
}

function Get-UnixTimestamp {
    return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

function Throw-PublicError {
    param(
        [Parameter(Mandatory = $true)][int]$Status,
        [Parameter(Mandatory = $true)][string]$Code,
        [Parameter(Mandatory = $true)][string]$Message
    )

    $exception = New-Object System.Exception -ArgumentList $Message
    $exception.Data["PublicStatus"] = $Status
    $exception.Data["PublicCode"] = $Code
    $exception.Data["PublicMessage"] = $Message
    throw $exception
}

function Get-PublicErrorInfo {
    param([Parameter(Mandatory = $true)]$ErrorRecord)

    $current = $ErrorRecord.Exception
    while ($null -ne $current) {
        if ($null -ne $current.Data["PublicMessage"]) {
            return [pscustomobject][ordered]@{
                Status = [int]$current.Data["PublicStatus"]
                Code = [string]$current.Data["PublicCode"]
                Message = [string]$current.Data["PublicMessage"]
            }
        }
        $current = $current.InnerException
    }

    return [pscustomobject][ordered]@{
        Status = 500
        Code = "internal_error"
        Message = "本機服務處理請求時發生錯誤，請重新啟動後再試。"
    }
}

function Get-ObjectValue {
    param(
        $Object,
        [Parameter(Mandatory = $true)][string]$Name,
        $Default = $null
    )

    if ($null -eq $Object) {
        return $Default
    }

    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($key in $Object.Keys) {
            if ([string]::Equals([string]$key, $Name, [StringComparison]::OrdinalIgnoreCase)) {
                return $Object[$key]
            }
        }
        return $Default
    }

    $property = $Object.PSObject.Properties | Where-Object {
        [string]::Equals($_.Name, $Name, [StringComparison]::OrdinalIgnoreCase)
    } | Select-Object -First 1
    if ($null -eq $property) {
        return $Default
    }
    return $property.Value
}

function ConvertTo-NormalizedLanguage {
    param($Language)

    $value = [string]$Language
    if ([string]::IsNullOrWhiteSpace($value)) {
        return "zh-tw"
    }
    $value = $value.Trim().ToLowerInvariant().Replace("_", "-")
    if (($value -eq "zh-hk") -or ($value -eq "zh-mo")) {
        return "zh-tw"
    }
    return $value
}

function ConvertTo-GenshinNameKey {
    param($Name)

    $value = [string]$Name
    if ([string]::IsNullOrWhiteSpace($value)) { return "" }
    $value = $value.Normalize([Text.NormalizationForm]::FormKC).Trim().ToLowerInvariant()
    return [regex]::Replace($value, '\s+', ' ')
}

function Get-GenshinItemMap {
    if ($null -ne $script:GenshinItemMap) {
        return $script:GenshinItemMap
    }

    if (-not (Test-Path -LiteralPath $script:GenshinItemMapPath -PathType Leaf)) {
        Throw-PublicError -Status 500 -Code "item_metadata_missing" -Message "原神道具索引遺失，請重新解壓縮完整發行包。"
    }
    $file = Get-Item -LiteralPath $script:GenshinItemMapPath
    if (($file.Length -le 0) -or ($file.Length -gt 2MB)) {
        Throw-PublicError -Status 500 -Code "item_metadata_invalid" -Message "原神道具索引已損壞，請重新解壓縮完整發行包。"
    }

    try {
        $strictUtf8 = New-Object Text.UTF8Encoding -ArgumentList $false, $true
        $document = $strictUtf8.GetString([IO.File]::ReadAllBytes($script:GenshinItemMapPath)) | ConvertFrom-Json
        if ([int](Get-ObjectValue -Object $document -Name "schemaVersion" -Default 0) -ne 1) {
            throw "Unsupported metadata schema."
        }

        $map = @{}
        foreach ($entry in @((Get-ObjectValue -Object $document -Name "items" -Default @()))) {
            if (($null -eq $entry) -or (@($entry).Count -lt 2)) { throw "Invalid metadata item." }
            $itemId = [string]$entry[0]
            if ($itemId -notmatch '^[0-9]+$') { throw "Invalid metadata item id." }
            foreach ($name in @($entry[1])) {
                $key = ConvertTo-GenshinNameKey -Name $name
                if ([string]::IsNullOrWhiteSpace($key)) { continue }
                if ($map.ContainsKey($key) -and (-not [string]::Equals([string]$map[$key], $itemId, [StringComparison]::Ordinal))) {
                    throw "Ambiguous metadata item name."
                }
                $map[$key] = $itemId
            }
        }
        if ($map.Count -lt 300) { throw "Metadata item count is unexpectedly small." }
        $script:GenshinItemMap = $map
    } catch {
        $public = Get-PublicErrorInfo -ErrorRecord $_
        if ($public.Code -ne "internal_error") { throw }
        Throw-PublicError -Status 500 -Code "item_metadata_invalid" -Message "原神道具索引無法讀取，請重新解壓縮完整發行包。"
    }
    return $script:GenshinItemMap
}

function Get-GenshinItemId {
    param([Parameter(Mandatory = $true)][string]$Name)

    $key = ConvertTo-GenshinNameKey -Name $Name
    if (-not [string]::IsNullOrWhiteSpace($key)) {
        $map = Get-GenshinItemMap
        if ($map.ContainsKey($key)) {
            return [string]$map[$key]
        }
    }
    Throw-PublicError -Status 409 -Code "unresolved_item_id" -Message "這筆原神紀錄尚未收錄於離線道具索引；請更新星塵檔案後再同步。"
}

function Set-RecordItemId {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$ItemId
    )

    if ($Record -is [System.Collections.IDictionary]) {
        $Record["item_id"] = $ItemId
        return
    }
    $property = $Record.PSObject.Properties | Where-Object { $_.Name -ieq "item_id" } | Select-Object -First 1
    if ($null -eq $property) {
        $Record | Add-Member -MemberType NoteProperty -Name "item_id" -Value $ItemId
    } else {
        $property.Value = $ItemId
    }
}

function Repair-GenshinItemIds {
    param([Parameter(Mandatory = $true)]$Archive)

    $repaired = 0
    $unresolved = 0
    foreach ($account in @((Get-ObjectValue -Object $Archive -Name "hk4e" -Default @()))) {
        foreach ($record in @((Get-ObjectValue -Object $account -Name "list" -Default @()))) {
            $itemId = [string](Get-ObjectValue -Object $record -Name "item_id" -Default "")
            if (-not [string]::IsNullOrWhiteSpace($itemId)) { continue }
            try {
                $name = [string](Get-ObjectValue -Object $record -Name "name" -Default (Get-ObjectValue -Object $record -Name "item_name" -Default ""))
                Set-RecordItemId -Record $record -ItemId (Get-GenshinItemId -Name $name)
                $repaired++
            } catch {
                $public = Get-PublicErrorInfo -ErrorRecord $_
                if ($public.Code -ne "unresolved_item_id") { throw }
                $unresolved++
            }
        }
    }
    return [pscustomobject][ordered]@{
        Archive = $Archive
        Repaired = $repaired
        Unresolved = $unresolved
    }
}

function Assert-ArchiveExportable {
    param([Parameter(Mandatory = $true)]$Archive)

    foreach ($game in @("hk4e", "hkrpg", "nap")) {
        foreach ($account in @((Get-ObjectValue -Object $Archive -Name $game -Default @()))) {
            foreach ($record in @((Get-ObjectValue -Object $account -Name "list" -Default @()))) {
                $itemId = [string](Get-ObjectValue -Object $record -Name "item_id" -Default "")
                if ([string]::IsNullOrWhiteSpace($itemId)) {
                    Throw-PublicError -Status 409 -Code "incomplete_item_metadata" -Message "部分紀錄尚未補齊 UIGF 道具 ID；請更新星塵檔案並重新開啟後再匯出。"
                }
            }
        }
    }
}

function New-EmptyArchive {
    return [pscustomobject][ordered]@{
        info = [pscustomobject][ordered]@{
            export_timestamp = [string](Get-UnixTimestamp)
            export_app = $script:ServiceName
            export_app_version = $script:ServiceVersion
            version = $script:UigfVersion
        }
        hk4e = @()
        hkrpg = @()
        nap = @()
    }
}

function ConvertTo-StandardRecord {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game,
        [string]$FallbackGachaType = "unknown"
    )

    $id = [string](Get-ObjectValue -Object $Record -Name "id" -Default "")
    if ([string]::IsNullOrWhiteSpace($id)) {
        Throw-PublicError -Status 400 -Code "invalid_uigf_record" -Message "匯入資料含有缺少 id 的抽卡紀錄。"
    }

    $time = [string](Get-ObjectValue -Object $Record -Name "time" -Default "")
    if ([string]::IsNullOrWhiteSpace($time)) {
        Throw-PublicError -Status 400 -Code "invalid_uigf_record" -Message "匯入資料含有缺少 time 的抽卡紀錄。"
    }

    $gachaType = [string](Get-ObjectValue -Object $Record -Name "gacha_type" -Default "")
    $uigfGachaType = [string](Get-ObjectValue -Object $Record -Name "uigf_gacha_type" -Default "")
    if ([string]::IsNullOrWhiteSpace($gachaType)) {
        if (-not [string]::IsNullOrWhiteSpace($uigfGachaType)) {
            $gachaType = $uigfGachaType
        } else {
            $gachaType = $FallbackGachaType
        }
    }
    if ([string]::IsNullOrWhiteSpace($uigfGachaType)) {
        $uigfGachaType = $gachaType
    }

    $name = [string](Get-ObjectValue -Object $Record -Name "name" -Default "")
    if ([string]::IsNullOrWhiteSpace($name)) {
        $name = [string](Get-ObjectValue -Object $Record -Name "item_name" -Default "未知項目")
    }

    $normalized = [ordered]@{
        id = $id
        item_id = [string](Get-ObjectValue -Object $Record -Name "item_id" -Default "")
        name = $name
        item_type = [string](Get-ObjectValue -Object $Record -Name "item_type" -Default "未知")
        rank_type = [string](Get-ObjectValue -Object $Record -Name "rank_type" -Default "3")
        count = [string](Get-ObjectValue -Object $Record -Name "count" -Default "1")
        time = $time
        gacha_type = $gachaType
    }

    if ($Game -eq "hk4e") {
        $normalized["uigf_gacha_type"] = $uigfGachaType
    }

    $gachaId = Get-ObjectValue -Object $Record -Name "gacha_id" -Default $null
    if (($null -ne $gachaId) -and (-not [string]::IsNullOrWhiteSpace([string]$gachaId))) {
        $normalized["gacha_id"] = [string]$gachaId
    }

    $isUp = Get-ObjectValue -Object $Record -Name "is_up" -Default $null
    if ($null -ne $isUp) {
        $normalized["is_up"] = $isUp
    }

    return [pscustomobject]$normalized
}

function Sort-RecordList {
    param([object[]]$Records)

    if ($null -eq $Records) {
        return @()
    }
    return @($Records | Sort-Object -Property @(
        @{ Expression = { [string](Get-ObjectValue -Object $_ -Name "time" -Default "") }; Ascending = $true },
        @{ Expression = { [string](Get-ObjectValue -Object $_ -Name "id" -Default "") }; Ascending = $true }
    ))
}

function ConvertTo-NormalizedArchive {
    param(
        [Parameter(Mandatory = $true)]$Document,
        [switch]$AllowEmptyInfo
    )

    if ($null -eq $Document) {
        Throw-PublicError -Status 400 -Code "invalid_uigf" -Message "資料不是有效的 UIGF JSON。"
    }

    $info = Get-ObjectValue -Object $Document -Name "info" -Default $null
    if ($null -eq $info) {
        if (-not $AllowEmptyInfo) {
            Throw-PublicError -Status 400 -Code "invalid_uigf" -Message "UIGF 資料缺少 info 欄位。"
        }
    } else {
        $version = [string](Get-ObjectValue -Object $info -Name "version" -Default "")
        if ($version -notmatch '^v4\.[0-9]+$') {
            Throw-PublicError -Status 400 -Code "unsupported_uigf" -Message "僅支援 UIGF v4.x；建議使用 v4.2。"
        }
    }

    $result = New-EmptyArchive
    foreach ($game in @("hk4e", "hkrpg", "nap")) {
        $rawAccounts = Get-ObjectValue -Object $Document -Name $game -Default @()
        if ($null -eq $rawAccounts) {
            $rawAccounts = @()
        }

        $accounts = New-Object System.Collections.ArrayList
        foreach ($rawAccount in @($rawAccounts)) {
            if ($null -eq $rawAccount) {
                continue
            }
            $uid = [string](Get-ObjectValue -Object $rawAccount -Name "uid" -Default "")
            if ([string]::IsNullOrWhiteSpace($uid)) {
                Throw-PublicError -Status 400 -Code "invalid_uigf_account" -Message "UIGF 帳號資料缺少 uid。"
            }

            $timezoneValue = Get-ObjectValue -Object $rawAccount -Name "timezone" -Default 8
            $timezone = 8
            if (-not [int]::TryParse([string]$timezoneValue, [ref]$timezone)) {
                $timezone = 8
            }

            $records = New-Object System.Collections.ArrayList
            $seenIds = @{}
            $rawList = Get-ObjectValue -Object $rawAccount -Name "list" -Default @()
            foreach ($rawRecord in @($rawList)) {
                if ($null -eq $rawRecord) {
                    continue
                }
                $record = ConvertTo-StandardRecord -Record $rawRecord -Game $game
                $recordId = [string]$record.id
                if ($seenIds.ContainsKey($recordId)) {
                    for ($index = 0; $index -lt $records.Count; $index++) {
                        if ([string]$records[$index].id -eq $recordId) {
                            $records[$index] = $record
                            break
                        }
                    }
                } else {
                    $seenIds[$recordId] = $true
                    [void]$records.Add($record)
                }
            }

            [void]$accounts.Add([pscustomobject][ordered]@{
                uid = $uid
                timezone = $timezone
                lang = ConvertTo-NormalizedLanguage (Get-ObjectValue -Object $rawAccount -Name "lang" -Default "zh-tw")
                list = @(Sort-RecordList -Records @($records.ToArray()))
            })
        }
        $result.$game = @($accounts.ToArray())
    }

    return $result
}

function Get-ArchiveRecordKeys {
    param([Parameter(Mandatory = $true)]$Archive)

    $keys = @{}
    foreach ($game in @("hk4e", "hkrpg", "nap")) {
        foreach ($account in @($Archive.$game)) {
            $uid = [string]$account.uid
            foreach ($record in @($account.list)) {
                $key = "$game|$uid|$([string]$record.id)"
                $keys[$key] = $true
            }
        }
    }
    return $keys
}

function Merge-UigfArchives {
    param(
        [Parameter(Mandatory = $true)]$Base,
        [Parameter(Mandatory = $true)]$Incoming
    )

    $baseKeys = Get-ArchiveRecordKeys -Archive $Base
    $accountMaps = @{}
    $recordMaps = @{}
    foreach ($game in @("hk4e", "hkrpg", "nap")) {
        $accountMaps[$game] = @{}
        $recordMaps[$game] = @{}
    }

    foreach ($source in @($Base, $Incoming)) {
        foreach ($game in @("hk4e", "hkrpg", "nap")) {
            foreach ($account in @($source.$game)) {
                $uid = [string]$account.uid
                if (-not $accountMaps[$game].ContainsKey($uid)) {
                    $accountMaps[$game][$uid] = [pscustomobject][ordered]@{
                        uid = $uid
                        timezone = [int]$account.timezone
                        lang = ConvertTo-NormalizedLanguage $account.lang
                    }
                    $recordMaps[$game][$uid] = @{}
                } else {
                    $accountMaps[$game][$uid].timezone = [int]$account.timezone
                    $accountMaps[$game][$uid].lang = ConvertTo-NormalizedLanguage $account.lang
                }

                foreach ($record in @($account.list)) {
                    $recordMaps[$game][$uid][[string]$record.id] = $record
                }
            }
        }
    }

    $merged = New-EmptyArchive
    foreach ($game in @("hk4e", "hkrpg", "nap")) {
        $accounts = New-Object System.Collections.ArrayList
        foreach ($uid in @($accountMaps[$game].Keys | Sort-Object)) {
            $metadata = $accountMaps[$game][$uid]
            $records = @(Sort-RecordList -Records @($recordMaps[$game][$uid].Values))
            [void]$accounts.Add([pscustomobject][ordered]@{
                uid = [string]$metadata.uid
                timezone = [int]$metadata.timezone
                lang = [string]$metadata.lang
                list = $records
            })
        }
        $merged.$game = @($accounts.ToArray())
    }

    $afterKeys = Get-ArchiveRecordKeys -Archive $merged
    $addedByGame = [ordered]@{ hk4e = 0; hkrpg = 0; nap = 0 }
    foreach ($key in $afterKeys.Keys) {
        if (-not $baseKeys.ContainsKey($key)) {
            $gameName = ([string]$key).Split('|')[0]
            $addedByGame[$gameName] = [int]$addedByGame[$gameName] + 1
        }
    }

    return [pscustomobject][ordered]@{
        Archive = $merged
        Added = ($afterKeys.Count - $baseKeys.Count)
        AddedByGame = [pscustomobject]$addedByGame
        Total = $afterKeys.Count
    }
}

function Get-ArchiveStatistics {
    param([Parameter(Mandatory = $true)]$Archive)

    $games = [ordered]@{}
    $totalRecords = 0
    $totalAccounts = 0
    foreach ($game in @("hk4e", "hkrpg", "nap")) {
        $accountCount = @($Archive.$game).Count
        $recordCount = 0
        foreach ($account in @($Archive.$game)) {
            $recordCount += @($account.list).Count
        }
        $games[$game] = [pscustomobject][ordered]@{
            accounts = $accountCount
            records = $recordCount
        }
        $totalAccounts += $accountCount
        $totalRecords += $recordCount
    }

    return [pscustomobject][ordered]@{
        accounts = $totalAccounts
        records = $totalRecords
        games = [pscustomobject]$games
    }
}

function Update-ArchiveStatisticsCache {
    param([Parameter(Mandatory = $true)]$Archive)

    # The service handles requests serially. Refreshing this snapshot only after
    # a successful read or atomic save keeps /api/status consistent with the
    # archive visible to the rest of the API without re-normalizing every record.
    $script:ArchiveStatisticsCache = Get-ArchiveStatistics -Archive $Archive
    return $script:ArchiveStatisticsCache
}

function Get-ArchiveStatusStatistics {
    if ($null -eq $script:ArchiveStatisticsCache) {
        # Start-StarDustArchiveService initializes the store before listening,
        # so this is only a defensive fallback for direct/test invocation.
        $archive = Read-Archive
        if ($null -eq $script:ArchiveStatisticsCache) {
            [void](Update-ArchiveStatisticsCache -Archive $archive)
        }
    }
    return $script:ArchiveStatisticsCache
}

function Save-Archive {
    param([Parameter(Mandatory = $true)]$Archive)

    $Archive.info.export_timestamp = [string](Get-UnixTimestamp)
    $Archive.info.export_app = $script:ServiceName
    $Archive.info.export_app_version = $script:ServiceVersion
    $Archive.info.version = $script:UigfVersion

    if (-not (Test-Path -LiteralPath $script:DataRoot -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $script:DataRoot -Force)
    }

    $json = $Archive | ConvertTo-Json -Depth 32
    $bytes = $script:Utf8NoBom.GetByteCount($json)
    if ($bytes -gt $script:MaxArchiveBytes) {
        Throw-PublicError -Status 413 -Code "archive_too_large" -Message "本機檔案已超過安全大小上限，請先匯出備份並整理資料。"
    }

    $temporaryPath = Join-Path $script:DataRoot ("archive.{0}.tmp" -f [Guid]::NewGuid().ToString("N"))
    try {
        [IO.File]::WriteAllText($temporaryPath, $json, $script:Utf8NoBom)
        if (Test-Path -LiteralPath $script:ArchivePath -PathType Leaf) {
            try {
                [IO.File]::Replace($temporaryPath, $script:ArchivePath, $null, $true)
            } catch {
                Move-Item -LiteralPath $temporaryPath -Destination $script:ArchivePath -Force
            }
        } else {
            Move-Item -LiteralPath $temporaryPath -Destination $script:ArchivePath -Force
        }
    } finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force
        }
    }

    # Do not publish new statistics until the atomic archive write succeeded.
    [void](Update-ArchiveStatisticsCache -Archive $Archive)
}

function New-ArchiveRepairBackup {
    if (-not (Test-Path -LiteralPath $script:ArchivePath -PathType Leaf)) { return "" }

    $backupRoot = [IO.Path]::GetFullPath((Join-Path $script:DataRoot "backups"))
    $dataBoundary = $script:DataRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $backupRoot.StartsWith($dataBoundary, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Unsafe archive backup path."
    }
    if (-not (Test-Path -LiteralPath $backupRoot -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $backupRoot -Force)
    }

    $fileName = "archive.before-item-id-repair-{0}-{1}.json" -f [DateTime]::UtcNow.ToString("yyyyMMdd-HHmmss"), [Guid]::NewGuid().ToString("N").Substring(0, 8)
    $backupPath = [IO.Path]::GetFullPath((Join-Path $backupRoot $fileName))
    $backupBoundary = $backupRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $backupPath.StartsWith($backupBoundary, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Unsafe archive backup file path."
    }
    Copy-Item -LiteralPath $script:ArchivePath -Destination $backupPath
    return $backupPath
}

function Read-Archive {
    if (-not (Test-Path -LiteralPath $script:ArchivePath -PathType Leaf)) {
        $empty = New-EmptyArchive
        Save-Archive -Archive $empty
        return $empty
    }

    $file = Get-Item -LiteralPath $script:ArchivePath
    if ($file.Length -gt $script:MaxArchiveBytes) {
        Throw-PublicError -Status 413 -Code "archive_too_large" -Message "本機檔案已超過安全大小上限，請還原較小的備份。"
    }

    try {
        $text = [IO.File]::ReadAllText($script:ArchivePath, [Text.Encoding]::UTF8)
        $document = $text | ConvertFrom-Json
    } catch {
        Throw-PublicError -Status 500 -Code "archive_corrupt" -Message "本機 archive.json 無法讀取；請先備份檔案後再修復或更換。"
    }
    $archive = ConvertTo-NormalizedArchive -Document $document
    $repair = Repair-GenshinItemIds -Archive $archive
    if ([int]$repair.Repaired -gt 0) {
        [void](New-ArchiveRepairBackup)
        Save-Archive -Archive $repair.Archive
        Write-RunLog -Level Info -Event "archive.item_ids.repaired" -Details ([ordered]@{
            repaired = [int]$repair.Repaired
            unresolved = [int]$repair.Unresolved
        })
    }
    if (([int]$repair.Unresolved -gt 0) -and (-not $script:RepairWarningLogged)) {
        $script:RepairWarningLogged = $true
        Write-RunLog -Level Warning -Event "archive.item_ids.incomplete" -Code "incomplete_item_metadata" -Details ([ordered]@{
            unresolved = [int]$repair.Unresolved
        })
    }
    [void](Update-ArchiveStatisticsCache -Archive $repair.Archive)
    return $repair.Archive
}

function Initialize-ArchiveStore {
    if (-not (Test-Path -LiteralPath $script:DataRoot -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $script:DataRoot -Force)
    }
    [void](Read-Archive)
}

function Get-HttpStatusReason {
    param([int]$Status)

    switch ($Status) {
        200 { return "OK" }
        400 { return "Bad Request" }
        401 { return "Unauthorized" }
        403 { return "Forbidden" }
        404 { return "Not Found" }
        405 { return "Method Not Allowed" }
        413 { return "Payload Too Large" }
        415 { return "Unsupported Media Type" }
        429 { return "Too Many Requests" }
        500 { return "Internal Server Error" }
        502 { return "Bad Gateway" }
        503 { return "Service Unavailable" }
        default { return "Response" }
    }
}

function Close-HttpContext {
    param($Context)

    if ($null -eq $Context) { return }
    try { $Context.Stream.Dispose() } catch { }
    try { $Context.Client.Close() } catch { }
}

function Write-HttpResponseHead {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)][int]$Status,
        [Parameter(Mandatory = $true)][string]$ContentType,
        [Parameter(Mandatory = $true)][long]$ContentLength,
        [System.Collections.IDictionary]$ExtraHeaders
    )

    $builder = New-Object Text.StringBuilder
    [void]$builder.Append("HTTP/1.1 $Status $(Get-HttpStatusReason -Status $Status)`r`n")
    [void]$builder.Append("Content-Type: $ContentType`r`n")
    [void]$builder.Append("Content-Length: $ContentLength`r`n")
    [void]$builder.Append("Connection: close`r`n")
    [void]$builder.Append("X-Content-Type-Options: nosniff`r`n")
    [void]$builder.Append("Referrer-Policy: no-referrer`r`n")
    if ($null -ne $ExtraHeaders) {
        foreach ($name in $ExtraHeaders.Keys) {
            $headerName = [string]$name
            $headerValue = [string]$ExtraHeaders[$name]
            if (($headerName -notmatch '^[A-Za-z0-9-]+$') -or ($headerValue -match '[\r\n]')) {
                continue
            }
            [void]$builder.Append("$headerName`: $headerValue`r`n")
        }
    }
    [void]$builder.Append("`r`n")
    $headerBytes = [Text.Encoding]::ASCII.GetBytes($builder.ToString())
    $Context.Stream.Write($headerBytes, 0, $headerBytes.Length)
    $Context.ResponseSent = $true
}

function Read-TcpHttpContext {
    param(
        [Parameter(Mandatory = $true)][Net.Sockets.TcpClient]$Client,
        [Parameter(Mandatory = $true)][Net.Sockets.NetworkStream]$Stream
    )

    $headerBuffer = New-Object IO.MemoryStream
    try {
        $state = 0
        while ($headerBuffer.Length -lt 32KB) {
            $value = $Stream.ReadByte()
            if ($value -lt 0) {
                Throw-PublicError -Status 400 -Code "incomplete_request" -Message "HTTP 請求不完整。"
            }
            $headerBuffer.WriteByte([byte]$value)
            switch ($state) {
                0 { if ($value -eq 13) { $state = 1 } }
                1 { if ($value -eq 10) { $state = 2 } elseif ($value -ne 13) { $state = 0 } }
                2 { if ($value -eq 13) { $state = 3 } else { $state = 0 } }
                3 { if ($value -eq 10) { $state = 4 } else { $state = 0 } }
            }
            if ($state -eq 4) { break }
        }
        if ($state -ne 4) {
            Throw-PublicError -Status 413 -Code "headers_too_large" -Message "HTTP 標頭超過安全大小上限。"
        }
        $headerText = [Text.Encoding]::ASCII.GetString($headerBuffer.ToArray())
    } finally {
        $headerBuffer.Dispose()
    }

    $lines = $headerText.Substring(0, $headerText.Length - 4).Split(@("`r`n"), [StringSplitOptions]::None)
    if ($lines.Count -lt 1) {
        Throw-PublicError -Status 400 -Code "invalid_request" -Message "HTTP 請求格式不正確。"
    }
    $requestParts = $lines[0].Split(' ')
    if (($requestParts.Count -ne 3) -or ($requestParts[0] -notmatch '^[A-Z]+$') -or
        ($requestParts[2] -notin @("HTTP/1.0", "HTTP/1.1"))) {
        Throw-PublicError -Status 400 -Code "invalid_request" -Message "HTTP 請求列格式不正確。"
    }

    $method = $requestParts[0]
    $target = $requestParts[1]
    if (($target.Length -gt 8192) -or (-not $target.StartsWith('/')) -or $target.StartsWith('//')) {
        Throw-PublicError -Status 400 -Code "invalid_target" -Message "HTTP 目標路徑格式不正確。"
    }

    $headers = @{}
    for ($index = 1; $index -lt $lines.Count; $index++) {
        $line = $lines[$index]
        $separator = $line.IndexOf(':')
        if ($separator -le 0) {
            Throw-PublicError -Status 400 -Code "invalid_headers" -Message "HTTP 標頭格式不正確。"
        }
        $name = $line.Substring(0, $separator).Trim()
        $value = $line.Substring($separator + 1).Trim()
        if ($name -notmatch '^[A-Za-z0-9-]+$') {
            Throw-PublicError -Status 400 -Code "invalid_headers" -Message "HTTP 標頭名稱不正確。"
        }
        if ($headers.ContainsKey($name)) {
            if ($name -ieq "Content-Length") {
                Throw-PublicError -Status 400 -Code "duplicate_content_length" -Message "HTTP Content-Length 不可重複。"
            }
            $headers[$name] = "$($headers[$name]), $value"
        } else {
            $headers[$name] = $value
        }
    }

    $hostHeader = [string](Get-ObjectValue -Object $headers -Name "Host" -Default "")
    if (-not [string]::Equals($hostHeader, "$($script:BindAddress):$($script:Port)", [StringComparison]::OrdinalIgnoreCase)) {
        Throw-PublicError -Status 400 -Code "invalid_host" -Message "HTTP Host 必須是本機服務位址。"
    }
    $transferEncoding = [string](Get-ObjectValue -Object $headers -Name "Transfer-Encoding" -Default "")
    if (-not [string]::IsNullOrWhiteSpace($transferEncoding)) {
        Throw-PublicError -Status 400 -Code "transfer_encoding_denied" -Message "本機服務不接受分塊請求。"
    }

    $contentLength = 0L
    $contentLengthText = [string](Get-ObjectValue -Object $headers -Name "Content-Length" -Default "0")
    if ((-not [long]::TryParse($contentLengthText, [ref]$contentLength)) -or ($contentLength -lt 0)) {
        Throw-PublicError -Status 400 -Code "invalid_content_length" -Message "HTTP Content-Length 不正確。"
    }
    if ($contentLength -gt $script:MaxImportBytes) {
        Throw-PublicError -Status 413 -Code "request_too_large" -Message "請求內容超過安全大小上限。"
    }

    $bodyBytes = New-Object byte[] ([int]$contentLength)
    $offset = 0
    while ($offset -lt $bodyBytes.Length) {
        $read = $Stream.Read($bodyBytes, $offset, $bodyBytes.Length - $offset)
        if ($read -le 0) {
            Throw-PublicError -Status 400 -Code "incomplete_body" -Message "HTTP 請求內容不完整。"
        }
        $offset += $read
    }

    $requestUri = $null
    if (-not [Uri]::TryCreate($script:Prefix.TrimEnd('/') + $target, [UriKind]::Absolute, [ref]$requestUri)) {
        Throw-PublicError -Status 400 -Code "invalid_target" -Message "HTTP 目標路徑格式不正確。"
    }

    return [pscustomobject][ordered]@{
        Client = $Client
        Stream = $Stream
        ResponseSent = $false
        DiagnosticId = New-DiagnosticId
        Request = [pscustomobject][ordered]@{
            HttpMethod = $method
            Url = $requestUri
            Headers = $headers
            RemoteEndPoint = $Client.Client.RemoteEndPoint
            ContentType = [string](Get-ObjectValue -Object $headers -Name "Content-Type" -Default "")
            ContentLength64 = $contentLength
            HasEntityBody = ($contentLength -gt 0)
            BodyBytes = $bodyBytes
        }
    }
}

function Read-RequestBytes {
    param(
        [Parameter(Mandatory = $true)]$Request,
        [Parameter(Mandatory = $true)][long]$MaximumBytes
    )

    if (($Request.ContentLength64 -gt $MaximumBytes) -or ($Request.ContentLength64 -lt -1)) {
        Throw-PublicError -Status 413 -Code "request_too_large" -Message "請求內容超過安全大小上限。"
    }
    if (-not $Request.HasEntityBody) {
        return ,(New-Object byte[] 0)
    }

    return ,([byte[]]$Request.BodyBytes)
}

function Read-RequestJson {
    param(
        [Parameter(Mandatory = $true)]$Request,
        [Parameter(Mandatory = $true)][long]$MaximumBytes
    )

    $contentType = [string]$Request.ContentType
    if (($contentType -split ';')[0].Trim().ToLowerInvariant() -ne "application/json") {
        Throw-PublicError -Status 415 -Code "json_required" -Message "此端點只接受 application/json。"
    }

    $bytes = Read-RequestBytes -Request $Request -MaximumBytes $MaximumBytes
    if ($bytes.Length -eq 0) {
        return [pscustomobject]@{}
    }

    try {
        $strictUtf8 = New-Object System.Text.UTF8Encoding -ArgumentList $false, $true
        $text = $strictUtf8.GetString($bytes)
        return ($text | ConvertFrom-Json)
    } catch {
        Throw-PublicError -Status 400 -Code "invalid_json" -Message "請求內容不是有效的 UTF-8 JSON。"
    }
}

function Test-RequestOrigin {
    param([Parameter(Mandatory = $true)]$Request)

    $fetchSite = [string]$Request.Headers["Sec-Fetch-Site"]
    if ($fetchSite -eq "cross-site") {
        Throw-PublicError -Status 403 -Code "cross_site_denied" -Message "為保護本機資料，已拒絕跨網站請求。"
    }

    $origin = [string]$Request.Headers["Origin"]
    if ([string]::IsNullOrWhiteSpace($origin)) {
        return
    }

    $originUri = $null
    if (-not [Uri]::TryCreate($origin, [UriKind]::Absolute, [ref]$originUri)) {
        Throw-PublicError -Status 403 -Code "origin_denied" -Message "為保護本機資料，已拒絕來源不明的請求。"
    }
    if (($originUri.Scheme -ne "http") -or
        ($originUri.Host -ne $script:BindAddress) -or
        ($originUri.Port -ne $script:Port)) {
        Throw-PublicError -Status 403 -Code "origin_denied" -Message "為保護本機資料，已拒絕非本機介面的請求。"
    }
}

function Write-ResponseBytes {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)][int]$Status,
        [Parameter(Mandatory = $true)][string]$ContentType,
        [Parameter(Mandatory = $true)][byte[]]$Bytes,
        [string]$FileName,
        [switch]$NoStore
    )

    $headers = [ordered]@{}
    if ($NoStore) {
        $headers["Cache-Control"] = "no-store"
    }
    if (-not [string]::IsNullOrWhiteSpace($FileName)) {
        $headers["Content-Disposition"] = "attachment; filename=`"$FileName`""
    }

    $requestUrl = Get-ObjectValue -Object $Context.Request -Name "Url" -Default $null
    $requestPath = if ($null -ne $requestUrl) { [string]$requestUrl.AbsolutePath } else { "" }
    if ($requestPath.StartsWith("/api/", [StringComparison]::OrdinalIgnoreCase)) {
        Write-RunLog -Level Info -Event "http.api.completed" -DiagnosticId ([string]$Context.DiagnosticId) -Details ([ordered]@{
            method = [string]$Context.Request.HttpMethod
            route = $requestPath
            status = $Status
        })
    }

    try {
        Write-HttpResponseHead -Context $Context -Status $Status -ContentType $ContentType -ContentLength $Bytes.Length -ExtraHeaders $headers
        if (($Context.Request.HttpMethod -ne "HEAD") -and ($Bytes.Length -gt 0)) {
            $Context.Stream.Write($Bytes, 0, $Bytes.Length)
        }
        $Context.Stream.Flush()
    } finally {
        Close-HttpContext -Context $Context
    }
}

function Write-JsonResponse {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)]$Value,
        [int]$Status = 200
    )

    $json = $Value | ConvertTo-Json -Depth 32
    $bytes = $script:Utf8NoBom.GetBytes($json)
    Write-ResponseBytes -Context $Context -Status $Status -ContentType "application/json; charset=utf-8" -Bytes $bytes -NoStore
}

function Write-ErrorResponse {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)]$Info
    )

    $diagnosticId = [string](Get-ObjectValue -Object $Context -Name "DiagnosticId" -Default "")
    $requestUrl = Get-ObjectValue -Object $Context.Request -Name "Url" -Default $null
    $requestPath = if ($null -ne $requestUrl) { [string]$requestUrl.AbsolutePath } else { "unknown" }
    $script:LastErrorCode = [string]$Info.Code
    $script:LastDiagnosticId = $diagnosticId
    Write-RunLog -Level Warning -Event "http.api.failed" -DiagnosticId $diagnosticId -Code ([string]$Info.Code) -Message ([string]$Info.Message) -Details ([ordered]@{
        method = [string]$Context.Request.HttpMethod
        route = $requestPath
        status = [int]$Info.Status
    })
    $payload = [pscustomobject][ordered]@{
        ok = $false
        diagnosticId = $diagnosticId
        error = [pscustomobject][ordered]@{
            code = [string]$Info.Code
            message = [string]$Info.Message
        }
    }
    try {
        Write-JsonResponse -Context $Context -Value $payload -Status ([int]$Info.Status)
    } catch {
        Close-HttpContext -Context $Context
    }
}

function Get-MimeType {
    param([Parameter(Mandatory = $true)][string]$Path)

    switch ([IO.Path]::GetExtension($Path).ToLowerInvariant()) {
        ".html" { return "text/html; charset=utf-8" }
        ".css" { return "text/css; charset=utf-8" }
        ".js" { return "text/javascript; charset=utf-8" }
        ".mjs" { return "text/javascript; charset=utf-8" }
        ".json" { return "application/json; charset=utf-8" }
        ".svg" { return "image/svg+xml" }
        ".png" { return "image/png" }
        ".jpg" { return "image/jpeg" }
        ".jpeg" { return "image/jpeg" }
        ".webp" { return "image/webp" }
        ".ico" { return "image/x-icon" }
        ".woff" { return "font/woff" }
        ".woff2" { return "font/woff2" }
        ".txt" { return "text/plain; charset=utf-8" }
        default { return "application/octet-stream" }
    }
}

function Write-StaticFile {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)][string]$Path
    )

    if (-not (Test-Path -LiteralPath $script:StaticRoot -PathType Container)) {
        Throw-PublicError -Status 503 -Code "ui_not_built" -Message "尚未找到 release/app，請先完成前端發行建置。"
    }

    try {
        $decoded = [Uri]::UnescapeDataString($Path)
    } catch {
        Throw-PublicError -Status 400 -Code "invalid_path" -Message "網址路徑格式不正確。"
    }
    if ($decoded.IndexOf([char]0) -ge 0) {
        Throw-PublicError -Status 400 -Code "invalid_path" -Message "網址路徑格式不正確。"
    }

    $relative = $decoded.TrimStart('/')
    if ([string]::IsNullOrWhiteSpace($relative)) {
        $relative = "index.html"
    }
    $relative = $relative.Replace('/', [IO.Path]::DirectorySeparatorChar)

    try {
        $fullPath = [IO.Path]::GetFullPath((Join-Path $script:StaticRoot $relative))
    } catch {
        Throw-PublicError -Status 400 -Code "invalid_path" -Message "網址路徑格式不正確。"
    }
    $rootBoundary = $script:StaticRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if ((-not $fullPath.StartsWith($rootBoundary, [StringComparison]::OrdinalIgnoreCase)) -and
        (-not [string]::Equals($fullPath, $script:StaticRoot, [StringComparison]::OrdinalIgnoreCase))) {
        Throw-PublicError -Status 403 -Code "path_denied" -Message "已拒絕存取發行目錄以外的檔案。"
    }

    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
        if ([string]::IsNullOrWhiteSpace([IO.Path]::GetExtension($relative))) {
            $fullPath = Join-Path $script:StaticRoot "index.html"
        }
    }
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
        Throw-PublicError -Status 404 -Code "not_found" -Message "找不到要求的頁面。"
    }

    $file = Get-Item -LiteralPath $fullPath
    $headers = [ordered]@{}
    if ([IO.Path]::GetFileName($fullPath) -eq "index.html") {
        $headers["Cache-Control"] = "no-cache"
    } else {
        $headers["Cache-Control"] = "public, max-age=3600"
    }

    try {
        Write-HttpResponseHead -Context $Context -Status 200 -ContentType (Get-MimeType -Path $fullPath) -ContentLength $file.Length -ExtraHeaders $headers
        if ($Context.Request.HttpMethod -ne "HEAD") {
            $stream = [IO.File]::OpenRead($fullPath)
            try {
                $stream.CopyTo($Context.Stream)
            } finally {
                $stream.Dispose()
            }
        }
        $Context.Stream.Flush()
    } finally {
        Close-HttpContext -Context $Context
    }
}

function ConvertTo-CsvField {
    param(
        $Value,
        [switch]$ExcelNumericText
    )

    $text = [string]$Value
    if ($ExcelNumericText -and ($text -match '^[0-9]+$')) {
        # Excel otherwise rounds long identifiers to 15 significant digits.
        return '"=""' + $text + '"""'
    }
    if ($text -match '^[=+\-@]') {
        $text = "'$text"
    }
    return '"' + $text.Replace('"', '""') + '"'
}

function Convert-ArchiveToCsvBytes {
    param([Parameter(Mandatory = $true)]$Archive)

    $builder = New-Object Text.StringBuilder
    [void]$builder.AppendLine("game,uid,time,pool,uigf_pool,rank,name,item_type,item_id,count,id")
    foreach ($game in @("hk4e", "hkrpg", "nap")) {
        foreach ($account in @($Archive.$game)) {
            foreach ($record in @($account.list)) {
                $values = @(
                    (ConvertTo-CsvField $game),
                    (ConvertTo-CsvField ([string]$account.uid) -ExcelNumericText),
                    (ConvertTo-CsvField ([string]$record.time)),
                    (ConvertTo-CsvField ([string]$record.gacha_type)),
                    (ConvertTo-CsvField ([string](Get-ObjectValue -Object $record -Name "uigf_gacha_type" -Default $record.gacha_type))),
                    (ConvertTo-CsvField ([string]$record.rank_type)),
                    (ConvertTo-CsvField ([string]$record.name)),
                    (ConvertTo-CsvField ([string]$record.item_type)),
                    (ConvertTo-CsvField ([string]$record.item_id) -ExcelNumericText),
                    (ConvertTo-CsvField ([string]$record.count)),
                    (ConvertTo-CsvField ([string]$record.id) -ExcelNumericText)
                )
                [void]$builder.AppendLine(($values -join ','))
            }
        }
    }
    return ,$script:Utf8WithBom.GetBytes($builder.ToString())
}

function Get-ImportDocument {
    param([Parameter(Mandatory = $true)]$Body)

    $archive = Get-ObjectValue -Object $Body -Name "archive" -Default $null
    if ($null -ne $archive) {
        return $archive
    }

    $text = Get-ObjectValue -Object $Body -Name "text" -Default $null
    if ($null -ne $text) {
        if (-not ($text -is [string])) {
            Throw-PublicError -Status 400 -Code "invalid_import" -Message "text 欄位必須是 UIGF JSON 文字。"
        }
        try {
            return ([string]$text | ConvertFrom-Json)
        } catch {
            Throw-PublicError -Status 400 -Code "invalid_uigf" -Message "匯入內容不是有效的 UIGF JSON。"
        }
    }

    return $Body
}

function ConvertFrom-QueryString {
    param([string]$Query)

    $values = @{}
    if ([string]::IsNullOrWhiteSpace($Query)) {
        return $values
    }
    foreach ($pair in $Query.TrimStart('?').Split('&')) {
        if ([string]::IsNullOrWhiteSpace($pair)) {
            continue
        }
        $separator = $pair.IndexOf('=')
        $namePart = $pair
        $valuePart = ""
        if ($separator -ge 0) {
            $namePart = $pair.Substring(0, $separator)
            $valuePart = $pair.Substring($separator + 1)
        }
        try {
            $name = [Uri]::UnescapeDataString($namePart.Replace('+', ' '))
            $value = [Uri]::UnescapeDataString($valuePart.Replace('+', ' '))
        } catch {
            Throw-PublicError -Status 400 -Code "invalid_gacha_url" -Message "抽卡網址格式不正確。"
        }
        if (-not [string]::IsNullOrWhiteSpace($name)) {
            $values[$name] = $value
        }
    }
    return $values
}

function ConvertTo-QueryString {
    param([Parameter(Mandatory = $true)][System.Collections.IDictionary]$Values)

    $parts = New-Object System.Collections.ArrayList
    foreach ($name in @($Values.Keys | Sort-Object)) {
        $encodedName = [Uri]::EscapeDataString([string]$name)
        $encodedValue = [Uri]::EscapeDataString([string]$Values[$name])
        [void]$parts.Add("$encodedName=$encodedValue")
    }
    return ($parts -join '&')
}

function Get-OfficialEndpointGame {
    param([Parameter(Mandatory = $true)][Uri]$Uri)

    $hostName = $Uri.DnsSafeHost.TrimEnd('.').ToLowerInvariant()
    $path = $Uri.AbsolutePath.TrimEnd('/')
    if (($hostName -match '^public-operation-hk4e(?:-sg)?\.(?:mihoyo\.com|hoyoverse\.com)$') -and
        [string]::Equals($path, "/gacha_info/api/getGachaLog", [StringComparison]::OrdinalIgnoreCase)) {
        return "hk4e"
    }
    if ($hostName -match '^public-operation-hkrpg(?:-sg)?\.(?:mihoyo\.com|hoyoverse\.com)$') {
        foreach ($allowedPath in @(
            "/common/hkrpg_gacha_record/api/getGachaLog",
            "/common/hkrpg_gacha_record/api/getLdGachaLog",
            "/common/gacha_record/api/getLdGachaLog",
            "/common/gacha_record/api/getGachaLog"
        )) {
            if ([string]::Equals($path, $allowedPath, [StringComparison]::OrdinalIgnoreCase)) {
                return "hkrpg"
            }
        }
    }
    if (($hostName -match '^public-operation-nap(?:-sg)?\.(?:mihoyo\.com|hoyoverse\.com)$') -and
        [string]::Equals($path, "/common/gacha_record/api/getGachaLog", [StringComparison]::OrdinalIgnoreCase)) {
        return "nap"
    }
    return ""
}

function Get-TrustedGachaPageGame {
    param([Parameter(Mandatory = $true)][Uri]$Uri)

    $hostName = $Uri.DnsSafeHost.TrimEnd('.').ToLowerInvariant()
    $path = $Uri.AbsolutePath.TrimEnd('/')
    $knownPages = @(
        [pscustomobject]@{ Game = "hk4e"; Host = "gs.hoyoverse.com"; Prefix = "/genshin/event/e20190909gacha" },
        [pscustomobject]@{ Game = "hk4e"; Host = "webstatic.mihoyo.com"; Prefix = "/hk4e/event/e20190909gacha" },
        [pscustomobject]@{ Game = "hkrpg"; Host = "gs.hoyoverse.com"; Prefix = "/hkrpg/event/e20211215gacha" },
        [pscustomobject]@{ Game = "hkrpg"; Host = "webstatic-sea.hoyoverse.com"; Prefix = "/hkrpg/event/e20211215gacha" },
        [pscustomobject]@{ Game = "hkrpg"; Host = "webstatic.mihoyo.com"; Prefix = "/hkrpg/event/e20211215gacha" },
        [pscustomobject]@{ Game = "nap"; Host = "gs.hoyoverse.com"; Prefix = "/nap/event/e20230424gacha" },
        [pscustomobject]@{ Game = "nap"; Host = "webstatic.mihoyo.com"; Prefix = "/nap/event/e20230424gacha" }
    )
    foreach ($knownPage in $knownPages) {
        if ((-not [string]::Equals($hostName, $knownPage.Host, [StringComparison]::OrdinalIgnoreCase)) -or
            (-not $path.StartsWith($knownPage.Prefix, [StringComparison]::OrdinalIgnoreCase))) {
            continue
        }
        $suffix = $path.Substring($knownPage.Prefix.Length)
        if (($suffix.Length -le 160) -and
            ($suffix -match '^[-a-z0-9._/]*$') -and
            (-not $suffix.Contains(".."))) {
            return [string]$knownPage.Game
        }
    }
    return ""
}

function ConvertTo-OfficialGachaApiUri {
    param(
        [Parameter(Mandatory = $true)][Uri]$SourceUri,
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game
    )

    $sourceHost = $SourceUri.DnsSafeHost.TrimEnd('.').ToLowerInvariant()
    $isMainland = $sourceHost.EndsWith(".mihoyo.com", [StringComparison]::OrdinalIgnoreCase)
    $hostName = ""
    $path = ""
    switch ($Game) {
        "hk4e" {
            $hostName = if ($isMainland) { "public-operation-hk4e.mihoyo.com" } else { "public-operation-hk4e-sg.hoyoverse.com" }
            $path = "/gacha_info/api/getGachaLog"
        }
        "hkrpg" {
            $hostName = if ($isMainland) { "public-operation-hkrpg.mihoyo.com" } else { "public-operation-hkrpg-sg.hoyoverse.com" }
            $path = "/common/hkrpg_gacha_record/api/getGachaLog"
        }
        "nap" {
            $hostName = if ($isMainland) { "public-operation-nap.mihoyo.com" } else { "public-operation-nap-sg.hoyoverse.com" }
            $path = "/common/gacha_record/api/getGachaLog"
        }
    }
    $builder = New-Object UriBuilder -ArgumentList "https", $hostName, 443, $path
    $builder.Query = $SourceUri.Query.TrimStart('?')
    $builder.Fragment = ""
    return $builder.Uri
}

function Resolve-CapturedGachaUrl {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [ValidateSet("", "hk4e", "hkrpg", "nap")][string]$RequestedGame = ""
    )

    if ([string]::IsNullOrWhiteSpace($Url) -or ($Url.Length -gt 8192)) {
        Throw-PublicError -Status 400 -Code "invalid_gacha_url" -Message "抽卡網址空白或長度不合理。"
    }

    $uri = $null
    if (-not [Uri]::TryCreate($Url.Trim(), [UriKind]::Absolute, [ref]$uri)) {
        Throw-PublicError -Status 400 -Code "invalid_gacha_url" -Message "抽卡網址格式不正確。"
    }
    if (($uri.Scheme -ne "https") -or ($uri.Port -ne 443) -or
        (-not [string]::IsNullOrWhiteSpace($uri.UserInfo))) {
        Throw-PublicError -Status 400 -Code "untrusted_gacha_url" -Message "只接受指定的米哈遊／HoYoverse 官方 HTTPS 抽卡端點。"
    }

    $game = Get-OfficialEndpointGame -Uri $uri
    if ([string]::IsNullOrWhiteSpace($game)) {
        $pageGame = Get-TrustedGachaPageGame -Uri $uri
        if (-not [string]::IsNullOrWhiteSpace($pageGame)) {
            $uri = ConvertTo-OfficialGachaApiUri -SourceUri $uri -Game $pageGame
            $game = $pageGame
        }
    }
    if ([string]::IsNullOrWhiteSpace($game)) {
        Throw-PublicError -Status 400 -Code "untrusted_gacha_url" -Message "網址不在允許的官方抽卡 host/path 白名單。"
    }

    $query = ConvertFrom-QueryString -Query $uri.Query
    $authKey = [string](Get-ObjectValue -Object $query -Name "authkey" -Default "")
    if ([string]::IsNullOrWhiteSpace($authKey)) {
        Throw-PublicError -Status 400 -Code "missing_authkey" -Message "抽卡網址缺少授權資訊；請在遊戲內重新開啟抽卡紀錄。"
    }

    $gameBiz = [string](Get-ObjectValue -Object $query -Name "game_biz" -Default "")
    $gameFromBiz = ""
    if ($gameBiz -match '^(?i)hk4e') { $gameFromBiz = "hk4e" }
    elseif ($gameBiz -match '^(?i)hkrpg') { $gameFromBiz = "hkrpg" }
    elseif ($gameBiz -match '^(?i)nap') { $gameFromBiz = "nap" }
    if ((-not [string]::IsNullOrWhiteSpace($gameFromBiz)) -and ($gameFromBiz -ne $game)) {
        Throw-PublicError -Status 400 -Code "game_mismatch" -Message "網址端點與 game_biz 不一致。"
    }
    if ((-not [string]::IsNullOrWhiteSpace($RequestedGame)) -and ($RequestedGame -ne $game)) {
        Throw-PublicError -Status 400 -Code "game_mismatch" -Message "指定的遊戲與抽卡網址不一致。"
    }

    $lang = ConvertTo-NormalizedLanguage (Get-ObjectValue -Object $query -Name "lang" -Default "zh-tw")
    $region = [string](Get-ObjectValue -Object $query -Name "region" -Default "")
    return [pscustomobject][ordered]@{
        Uri = $uri
        Query = $query
        Game = $game
        Lang = $lang
        Region = $region
    }
}

function Get-RegionTimezone {
    param([string]$Region)

    switch -Regex ($Region.ToLowerInvariant()) {
        '^(os_usa|prod_official_usa|prod_gf_us)' { return -5 }
        '^(os_euro|prod_official_eur(?:o)?|prod_gf_eu)' { return 1 }
        '^(os_asia|os_cht|prod_official_asia|prod_official_cht)' { return 8 }
        '^(prod_gf_(?:jp|sg|cn)|cn_|prod_qd_)' { return 8 }
        default {
            return [int][Math]::Round([TimeZoneInfo]::Local.GetUtcOffset([DateTime]::Now).TotalHours)
        }
    }
}

function Get-GachaPools {
    param([Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game)

    switch ($Game) {
        "hk4e" {
            return @(
                [pscustomobject]@{ Type = "100"; Optional = $false },
                [pscustomobject]@{ Type = "200"; Optional = $false },
                [pscustomobject]@{ Type = "301"; Optional = $false },
                [pscustomobject]@{ Type = "302"; Optional = $false },
                [pscustomobject]@{ Type = "500"; Optional = $true }
            )
        }
        "hkrpg" {
            return @(
                [pscustomobject]@{ Type = "1"; Optional = $false },
                [pscustomobject]@{ Type = "2"; Optional = $false },
                [pscustomobject]@{ Type = "11"; Optional = $false },
                [pscustomobject]@{ Type = "12"; Optional = $false },
                [pscustomobject]@{ Type = "21"; Optional = $true },
                [pscustomobject]@{ Type = "22"; Optional = $true }
            )
        }
        "nap" {
            return @(
                [pscustomobject]@{ Type = "1"; Optional = $false },
                [pscustomobject]@{ Type = "2"; Optional = $false },
                [pscustomobject]@{ Type = "3"; Optional = $false },
                [pscustomobject]@{ Type = "5"; Optional = $true; HasFallback = $true }
            )
        }
    }
}

function New-PrivateHttpClient {
    [void][Reflection.Assembly]::LoadWithPartialName("System.Net.Http")
    $handler = New-Object Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $false
    $handler.UseProxy = $false
    $handler.UseCookies = $false
    $handler.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
    $client = New-Object Net.Http.HttpClient -ArgumentList $handler, $true
    $client.Timeout = [TimeSpan]::FromSeconds(20)
    $client.MaxResponseContentBufferSize = 2MB
    $client.DefaultRequestHeaders.UserAgent.ParseAdd("StarDustArchive/$($script:ServiceVersion)")
    return $client
}

function New-GachaPageUri {
    param(
        [Parameter(Mandatory = $true)]$Captured,
        [Parameter(Mandatory = $true)][string]$PoolType,
        [Parameter(Mandatory = $true)][int]$Page,
        [Parameter(Mandatory = $true)][string]$EndId,
        [switch]$Fallback
    )

    $query = @{}
    foreach ($key in $Captured.Query.Keys) {
        $query[[string]$key] = [string]$Captured.Query[$key]
    }
    if ($Captured.Game -eq "hk4e") {
        # Genshin omits item_id. Request one of the four languages included in
        # the bundled offline index so every new response can be made UIGF-valid.
        $query["lang"] = if ($Captured.Uri.DnsSafeHost.EndsWith(".mihoyo.com", [StringComparison]::OrdinalIgnoreCase)) { "zh-cn" } else { "zh-tw" }
    }
    # The official API uses end_id as its cursor.  Keep page at 1 so the cursor
    # cannot skip a page when the upstream list changes during a long sync.
    $query["page"] = "1"
    $query["size"] = "20"
    $query["end_id"] = $EndId
    if ($Captured.Game -eq "nap") {
        $query["real_gacha_type"] = $PoolType
        if (($PoolType -eq "5") -and (-not $Fallback)) {
            $query["gacha_type"] = "5001"
        } else {
            $query["gacha_type"] = $PoolType
        }
    } else {
        [void]$query.Remove("real_gacha_type")
        $query["gacha_type"] = $PoolType
    }

    $builder = New-Object UriBuilder -ArgumentList $Captured.Uri
    if ($Captured.Game -eq "hkrpg") {
        if ($PoolType -in @("21", "22")) {
            $builder.Path = "/common/hkrpg_gacha_record/api/getLdGachaLog"
        } else {
            $builder.Path = "/common/hkrpg_gacha_record/api/getGachaLog"
        }
    }
    $builder.Query = ConvertTo-QueryString -Values $query
    return $builder.Uri
}

function Invoke-GachaPage {
    param(
        [Parameter(Mandatory = $true)][Net.Http.HttpClient]$Client,
        [Parameter(Mandatory = $true)][Uri]$Uri,
        [switch]$OptionalPool,
        [int]$RateLimitAttempt = 0
    )

    $responseText = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $response = $null
        try {
            $response = $Client.GetAsync($Uri).GetAwaiter().GetResult()
            $status = [int]$response.StatusCode
            if (($status -ge 300) -and ($status -lt 400)) {
                Throw-PublicError -Status 502 -Code "redirect_denied" -Message "官方服務要求重新導向；為保護授權資訊，請回到遊戲重新取得網址。"
            }
            if (($status -eq 429) -or ($status -ge 500)) {
                if ($attempt -lt 3) {
                    Start-Sleep -Milliseconds (400 * $attempt)
                    continue
                }
                Throw-PublicError -Status 502 -Code "upstream_busy" -Message "官方抽卡服務暫時忙碌，請稍後再試。"
            }
            if (-not $response.IsSuccessStatusCode) {
                Throw-PublicError -Status 502 -Code "upstream_rejected" -Message "官方抽卡服務拒絕請求，請在遊戲內重新開啟抽卡紀錄後再試。"
            }
            $responseText = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            break
        } catch {
            $public = Get-PublicErrorInfo -ErrorRecord $_
            if ($public.Code -ne "internal_error") {
                throw
            }
            if ($attempt -ge 3) {
                Throw-PublicError -Status 502 -Code "upstream_unreachable" -Message "無法連線至官方抽卡服務，請檢查網路後再試。"
            }
            Start-Sleep -Milliseconds (400 * $attempt)
        } finally {
            if ($null -ne $response) {
                $response.Dispose()
            }
        }
    }

    try {
        $payload = $responseText | ConvertFrom-Json
    } catch {
        Throw-PublicError -Status 502 -Code "invalid_upstream_response" -Message "官方抽卡服務回應格式異常，請稍後再試。"
    }
    $retcodeText = [string](Get-ObjectValue -Object $payload -Name "retcode" -Default "-1")
    $retcode = -1
    [void][int]::TryParse($retcodeText, [ref]$retcode)
    if ($retcode -ne 0) {
        if ($retcode -eq -110) {
            if ($RateLimitAttempt -ge 3) {
                Throw-PublicError -Status 429 -Code "upstream_rate_limited" -Message "官方抽卡服務要求稍候，請隔一分鐘後再試。"
            }
            $backoff = [int](700 * [Math]::Pow(2, $RateLimitAttempt))
            Start-Sleep -Milliseconds $backoff
            return Invoke-GachaPage -Client $Client -Uri $Uri -OptionalPool:$OptionalPool -RateLimitAttempt ($RateLimitAttempt + 1)
        }
        if ($OptionalPool -and ($retcode -in @(-120, -102, -1))) {
            return $null
        }
        if ($retcode -in @(-100, -101, -120, -10001)) {
            Throw-PublicError -Status 401 -Code "gacha_url_expired" -Message "抽卡網址已過期或無效，請在遊戲內重新開啟抽卡紀錄後再同步。"
        }
        Throw-PublicError -Status 502 -Code "upstream_error" -Message "官方抽卡服務未能提供紀錄（代碼 $retcode）。"
    }

    $data = Get-ObjectValue -Object $payload -Name "data" -Default $null
    if ($null -eq $data) {
        Throw-PublicError -Status 502 -Code "invalid_upstream_response" -Message "官方抽卡服務回應缺少資料。"
    }
    return $data
}

function Convert-ApiItemToRecord {
    param(
        [Parameter(Mandatory = $true)]$Item,
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game,
        [Parameter(Mandatory = $true)][string]$PoolType
    )

    $apiGachaType = [string](Get-ObjectValue -Object $Item -Name "gacha_type" -Default $PoolType)
    $uigfGachaType = [string](Get-ObjectValue -Object $Item -Name "uigf_gacha_type" -Default $apiGachaType)
    if (($Game -eq "hk4e") -and ($apiGachaType -eq "400")) {
        $uigfGachaType = "301"
    }

    $record = [pscustomobject][ordered]@{
        id = [string](Get-ObjectValue -Object $Item -Name "id" -Default "")
        item_id = [string](Get-ObjectValue -Object $Item -Name "item_id" -Default "")
        name = [string](Get-ObjectValue -Object $Item -Name "name" -Default (Get-ObjectValue -Object $Item -Name "item_name" -Default "未知項目"))
        item_type = [string](Get-ObjectValue -Object $Item -Name "item_type" -Default "未知")
        rank_type = [string](Get-ObjectValue -Object $Item -Name "rank_type" -Default "3")
        count = [string](Get-ObjectValue -Object $Item -Name "count" -Default "1")
        time = [string](Get-ObjectValue -Object $Item -Name "time" -Default "")
        gacha_type = $apiGachaType
        uigf_gacha_type = $uigfGachaType
        gacha_id = [string](Get-ObjectValue -Object $Item -Name "gacha_id" -Default "")
    }
    if (($Game -eq "hk4e") -and [string]::IsNullOrWhiteSpace([string]$record.item_id)) {
        $record.item_id = Get-GenshinItemId -Name ([string]$record.name)
    }
    return ConvertTo-StandardRecord -Record $record -Game $Game -FallbackGachaType $PoolType
}

function Get-StandardGameMetadata {
    param([Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game)

    switch ($Game) {
        "hk4e" {
            return [pscustomobject][ordered]@{
                Folders = @("Genshin Impact", "原神")
                DataLeaves = @("GenshinImpact_Data", "YuanShen_Data")
                GameIds = @("hk4e_global", "hk4e_cn")
                Executables = @("GenshinImpact", "YuanShen")
            }
        }
        "hkrpg" {
            return [pscustomobject][ordered]@{
                Folders = @("Star Rail", "Honkai Star Rail", "崩坏：星穹铁道", "崩壞：星穹鐵道")
                DataLeaves = @("StarRail_Data")
                GameIds = @("hkrpg_global", "hkrpg_cn")
                Executables = @("StarRail")
            }
        }
        "nap" {
            return [pscustomobject][ordered]@{
                Folders = @("ZenlessZoneZero", "Zenless Zone Zero", "绝区零", "絕區零")
                DataLeaves = @("ZenlessZoneZero_Data")
                GameIds = @("nap_global", "nap_cn")
                Executables = @("ZenlessZoneZero")
            }
        }
    }
}

function Get-UserProfileRoot {
    $candidates = New-Object System.Collections.ArrayList
    $folderPath = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
    if (-not [string]::IsNullOrWhiteSpace($folderPath)) {
        [void]$candidates.Add($folderPath)
    }

    $environmentProfile = [Environment]::GetEnvironmentVariable("USERPROFILE", "Process")
    if (-not [string]::IsNullOrWhiteSpace($environmentProfile)) {
        [void]$candidates.Add($environmentProfile)
    }

    $localAppData = [Environment]::GetEnvironmentVariable("LOCALAPPDATA", "Process")
    if (-not [string]::IsNullOrWhiteSpace($localAppData)) {
        try {
            [void]$candidates.Add([IO.Path]::GetFullPath((Join-Path $localAppData "..\..")))
        } catch {
            # Ignore malformed environment values and continue to other fallbacks.
        }
    }

    $homeDrive = [Environment]::GetEnvironmentVariable("HOMEDRIVE", "Process")
    $homePath = [Environment]::GetEnvironmentVariable("HOMEPATH", "Process")
    if ((-not [string]::IsNullOrWhiteSpace($homeDrive)) -and
        (-not [string]::IsNullOrWhiteSpace($homePath))) {
        [void]$candidates.Add("$homeDrive$homePath")
    }

    $seen = @{}
    foreach ($candidate in $candidates) {
        try {
            $fullPath = [IO.Path]::GetFullPath([string]$candidate)
        } catch {
            continue
        }
        if ((-not $seen.ContainsKey($fullPath)) -and
            (Test-Path -LiteralPath $fullPath -PathType Container)) {
            return $fullPath
        }
        $seen[$fullPath] = $true
    }
    return ""
}

function Get-LocalLowRoots {
    $results = New-Object System.Collections.ArrayList
    $seen = @{}
    $profile = Get-UserProfileRoot
    $candidates = New-Object System.Collections.ArrayList
    if (-not [string]::IsNullOrWhiteSpace($profile)) {
        [void]$candidates.Add((Join-Path $profile "AppData\LocalLow"))
    }
    $localAppData = [Environment]::GetEnvironmentVariable("LOCALAPPDATA", "Process")
    if (-not [string]::IsNullOrWhiteSpace($localAppData)) {
        try { [void]$candidates.Add([IO.Path]::GetFullPath((Join-Path $localAppData "..\LocalLow"))) } catch { }
    }
    foreach ($candidate in $candidates) {
        try { $fullPath = [IO.Path]::GetFullPath([string]$candidate) } catch { continue }
        if ((Test-Path -LiteralPath $fullPath -PathType Container) -and (-not $seen.ContainsKey($fullPath))) {
            $seen[$fullPath] = $true
            [void]$results.Add($fullPath)
        }
    }
    return @($results.ToArray())
}

function Get-StandardGameLogs {
    param([Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game)

    $metadata = Get-StandardGameMetadata -Game $Game
    $paths = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($localLow in @(Get-LocalLowRoots)) {
        foreach ($vendor in @("miHoYo", "HoYoverse", "Cognosphere")) {
            foreach ($folder in $metadata.Folders) {
                foreach ($fileName in @("output_log.txt", "Player.log", "Player-prev.log")) {
                    $path = Join-Path (Join-Path (Join-Path $localLow $vendor) $folder) $fileName
                    if ((Test-Path -LiteralPath $path -PathType Leaf) -and (-not $seen.ContainsKey($path))) {
                        $seen[$path] = $true
                        [void]$paths.Add((Get-Item -LiteralPath $path))
                    }
                }
            }
        }
    }
    return @($paths.ToArray() | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 36)
}

function Resolve-GameRootToDataPaths {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game
    )

    $metadata = Get-StandardGameMetadata -Game $Game
    $results = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($Root)) { return @() }
    try { $fullRoot = [IO.Path]::GetFullPath($Root.Trim().Trim('"')) } catch { return @() }
    if (-not (Test-Path -LiteralPath $fullRoot -PathType Container)) { return @() }
    $leaf = [IO.Path]::GetFileName($fullRoot.TrimEnd('\', '/'))
    foreach ($allowedLeaf in $metadata.DataLeaves) {
        if ([string]::Equals($leaf, $allowedLeaf, [StringComparison]::OrdinalIgnoreCase)) {
            [void]$results.Add($fullRoot)
            return @($results.ToArray())
        }
        $candidate = Join-Path $fullRoot $allowedLeaf
        if (Test-Path -LiteralPath $candidate -PathType Container) {
            [void]$results.Add([IO.Path]::GetFullPath($candidate))
        }
    }
    return @($results.ToArray())
}

function Get-HypRegisteredDataPaths {
    param([Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game)

    $metadata = Get-StandardGameMetadata -Game $Game
    $results = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($view in @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)) {
        $baseKey = $null
        try {
            $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::CurrentUser, $view)
            foreach ($vendor in @("Cognosphere", "miHoYo")) {
                foreach ($gameId in $metadata.GameIds) {
                    $subKey = $null
                    try {
                        $subKey = $baseKey.OpenSubKey("Software\$vendor\HYP\1_0\$gameId", $false)
                        if ($null -eq $subKey) { continue }
                        $root = [string]$subKey.GetValue("GameInstallPath", $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                        foreach ($dataPath in @(Resolve-GameRootToDataPaths -Root $root -Game $Game)) {
                            if (-not $seen.ContainsKey($dataPath)) {
                                $seen[$dataPath] = $true
                                [void]$results.Add($dataPath)
                            }
                        }
                    } catch {
                        continue
                    } finally {
                        if ($null -ne $subKey) { $subKey.Dispose() }
                    }
                }
            }
        } catch {
            continue
        } finally {
            if ($null -ne $baseKey) { $baseKey.Dispose() }
        }
    }
    return @($results.ToArray())
}

function Get-RunningGameDataPaths {
    param([Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game)

    $metadata = Get-StandardGameMetadata -Game $Game
    $results = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($executableName in $metadata.Executables) {
        foreach ($process in @(Get-Process -Name $executableName -ErrorAction SilentlyContinue)) {
            try {
                $root = Split-Path -Parent $process.MainModule.FileName
                foreach ($dataPath in @(Resolve-GameRootToDataPaths -Root $root -Game $Game)) {
                    if (-not $seen.ContainsKey($dataPath)) {
                        $seen[$dataPath] = $true
                        [void]$results.Add($dataPath)
                    }
                }
            } catch {
                continue
            }
        }
    }
    return @($results.ToArray())
}

function Get-DefaultInstallDataPaths {
    param([Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game)

    $relativePaths = @()
    switch ($Game) {
        "hk4e" {
            $relativePaths = @(
                "Genshin Impact game\GenshinImpact_Data",
                "Genshin Impact\GenshinImpact_Data",
                "Genshin Impact\Genshin Impact game\GenshinImpact_Data",
                "YuanShen Game\YuanShen_Data"
            )
        }
        "hkrpg" {
            $relativePaths = @(
                "Star Rail Games\StarRail_Data",
                "Honkai Star Rail game\StarRail_Data",
                "Star Rail\StarRail_Data",
                "Star Rail\Games\StarRail_Data"
            )
        }
        "nap" {
            $relativePaths = @(
                "ZenlessZoneZero Game\ZenlessZoneZero_Data",
                "Zenless Zone Zero Game\ZenlessZoneZero_Data",
                "ZenlessZoneZero\ZenlessZoneZero_Data",
                "Zenless Zone Zero\ZenlessZoneZero Game\ZenlessZoneZero_Data"
            )
        }
    }

    $searchRoots = New-Object System.Collections.ArrayList
    foreach ($environmentName in @("ProgramFiles", "ProgramFiles(x86)")) {
        $programFiles = [Environment]::GetEnvironmentVariable($environmentName)
        if (-not [string]::IsNullOrWhiteSpace($programFiles)) {
            [void]$searchRoots.Add((Join-Path $programFiles "HoYoPlay\games"))
            [void]$searchRoots.Add($programFiles)
        }
    }
    foreach ($drive in @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrWhiteSpace($drive.Root)) { continue }
        [void]$searchRoots.Add((Join-Path $drive.Root "HoYoPlay\games"))
        [void]$searchRoots.Add((Join-Path $drive.Root "Games\HoYoPlay\games"))
    }

    $results = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($dataPath in @((Get-RunningGameDataPaths -Game $Game) + (Get-HypRegisteredDataPaths -Game $Game))) {
        if (-not $seen.ContainsKey($dataPath)) {
            $seen[$dataPath] = $true
            [void]$results.Add($dataPath)
        }
    }
    $overrideRoots = [Environment]::GetEnvironmentVariable("STARDUST_GAME_ROOTS", "Process")
    if (-not [string]::IsNullOrWhiteSpace($overrideRoots)) {
        foreach ($overrideRoot in $overrideRoots.Split(';')) {
            foreach ($dataPath in @(Resolve-GameRootToDataPaths -Root $overrideRoot -Game $Game)) {
                if (-not $seen.ContainsKey($dataPath)) {
                    $seen[$dataPath] = $true
                    [void]$results.Add($dataPath)
                }
            }
        }
    }
    foreach ($root in $searchRoots) {
        foreach ($relativePath in $relativePaths) {
            try { $candidate = [IO.Path]::GetFullPath((Join-Path $root $relativePath)) } catch { continue }
            if ((Test-Path -LiteralPath $candidate -PathType Container) -and (-not $seen.ContainsKey($candidate))) {
                $seen[$candidate] = $true
                [void]$results.Add($candidate)
            }
        }
    }
    return @($results.ToArray())
}

function Read-BoundedFileTailText {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$MaximumBytes = 8MB
    )

    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $length = [Math]::Min([long]$MaximumBytes, $stream.Length)
        if ($stream.Length -gt $length) {
            [void]$stream.Seek(-1 * $length, [IO.SeekOrigin]::End)
        }
        $buffer = New-Object byte[] ([int]$length)
        $offset = 0
        while ($offset -lt $buffer.Length) {
            $read = $stream.Read($buffer, $offset, $buffer.Length - $offset)
            if ($read -le 0) { break }
            $offset += $read
        }
        if ($offset -lt $buffer.Length) {
            $actual = New-Object byte[] $offset
            [Array]::Copy($buffer, $actual, $offset)
            $buffer = $actual
        }
        return [Text.Encoding]::UTF8.GetString($buffer)
    } finally {
        $stream.Dispose()
    }
}

function Read-BoundedFileSampleText {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$MaximumBytes = 8MB
    )

    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        if ($stream.Length -le $MaximumBytes) {
            $buffer = New-Object byte[] ([int]$stream.Length)
            $read = $stream.Read($buffer, 0, $buffer.Length)
            if ($read -lt $buffer.Length) {
                $actual = New-Object byte[] $read
                [Array]::Copy($buffer, $actual, $read)
                $buffer = $actual
            }
            return [Text.Encoding]::UTF8.GetString($buffer)
        }

        $half = [int][Math]::Floor($MaximumBytes / 2)
        $head = New-Object byte[] $half
        $headRead = $stream.Read($head, 0, $head.Length)
        [void]$stream.Seek(-1 * $half, [IO.SeekOrigin]::End)
        $tail = New-Object byte[] $half
        $tailRead = $stream.Read($tail, 0, $tail.Length)
        $headText = [Text.Encoding]::UTF8.GetString($head, 0, $headRead)
        $tailText = [Text.Encoding]::UTF8.GetString($tail, 0, $tailRead)
        return "$headText`n$tailText"
    } finally {
        $stream.Dispose()
    }
}

function Get-ValidatedDataPathsFromLog {
    param(
        [Parameter(Mandatory = $true)][string]$Text,
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game
    )

    $metadata = Get-StandardGameMetadata -Game $Game
    $results = New-Object System.Collections.ArrayList
    $seen = @{}
    $pattern = '(?i)(?<path>[a-z]:[\\/][^''"\r\n<>]{1,260}?_Data)(?=[\\/])'
    $matches = [regex]::Matches($Text, $pattern)
    foreach ($match in @($matches | Select-Object -First 32)) {
        $candidate = $match.Groups["path"].Value.Replace('/', [IO.Path]::DirectorySeparatorChar)
        try {
            $fullPath = [IO.Path]::GetFullPath($candidate)
        } catch {
            continue
        }
        $leaf = [IO.Path]::GetFileName($fullPath.TrimEnd('\', '/'))
        $allowed = $false
        foreach ($allowedLeaf in $metadata.DataLeaves) {
            if ([string]::Equals($leaf, $allowedLeaf, [StringComparison]::OrdinalIgnoreCase)) {
                $allowed = $true
                break
            }
        }
        if ($allowed -and (Test-Path -LiteralPath $fullPath -PathType Container) -and (-not $seen.ContainsKey($fullPath))) {
            $seen[$fullPath] = $true
            [void]$results.Add($fullPath)
        }
    }
    return @($results.ToArray())
}

function Get-BoundedCacheCandidates {
    param([Parameter(Mandatory = $true)][string[]]$DataPaths)

    $priorityFiles = New-Object System.Collections.ArrayList
    $recentFiles = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($dataPath in @($DataPaths | Select-Object -First 12)) {
        $webCaches = Join-Path $dataPath "webCaches"
        if (-not (Test-Path -LiteralPath $webCaches -PathType Container)) {
            continue
        }

        $versionRoots = New-Object System.Collections.ArrayList
        foreach ($directory in @(Get-ChildItem -LiteralPath $webCaches -Directory -ErrorAction SilentlyContinue |
            Sort-Object -Property @(
                @{ Expression = {
                    $version = New-Object Version 0, 0
                    if ([Version]::TryParse($_.Name, [ref]$version)) { $version } else { New-Object Version 0, 0 }
                }; Descending = $true },
                @{ Expression = { $_.LastWriteTimeUtc }; Descending = $true }
            ) | Select-Object -First 8)) {
            [void]$versionRoots.Add($directory)
        }
        [void]$versionRoots.Add((Get-Item -LiteralPath $webCaches))

        foreach ($versionRoot in $versionRoots) {
            foreach ($relativeCache in @("Cache\Cache_Data", "cache\Cache_Data")) {
                $cacheData = Join-Path $versionRoot.FullName $relativeCache
                if (-not (Test-Path -LiteralPath $cacheData -PathType Container)) {
                    continue
                }
                # Chromium's active gacha cache key is commonly stored in data_2.
                # These block files can keep an old LastWriteTime until the webview
                # flushes metadata, so they must not compete with newer f_* entries.
                foreach ($fileName in @("data_2", "data_1", "data_3", "data_0")) {
                    $filePath = Join-Path $cacheData $fileName
                    if ((Test-Path -LiteralPath $filePath -PathType Leaf) -and
                        (-not $seen.ContainsKey($filePath))) {
                        $seen[$filePath] = $true
                        [void]$priorityFiles.Add((Get-Item -LiteralPath $filePath))
                    }
                }

                foreach ($file in @(Get-ChildItem -LiteralPath $cacheData -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match '^f_[0-9a-f]+$' } |
                    Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 12)) {
                    if (-not $seen.ContainsKey($file.FullName)) {
                        $seen[$file.FullName] = $true
                        [void]$recentFiles.Add($file)
                    }
                }
            }
        }
    }
    $priority = @($priorityFiles.ToArray() | Select-Object -First 96)
    $recent = @($recentFiles.ToArray() | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 96)
    return @($priority + $recent)
}

function Find-ValidGachaUrlInText {
    param(
        [Parameter(Mandatory = $true)][string]$Text,
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game
    )

    $normalized = $Text.Replace('\/', '/').Replace('\u0026', '&').Replace('\x26', '&').Replace('&amp;', '&')
    $regex = New-Object Text.RegularExpressions.Regex -ArgumentList @(
        'https://[^\s"''<>\\\x00-\x1F]{10,8192}',
        ([Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [Text.RegularExpressions.RegexOptions]::CultureInvariant),
        ([TimeSpan]::FromSeconds(2))
    )
    try {
        $urlMatches = $regex.Matches($normalized)
    } catch {
        return $null
    }

    # Do not name this collection $matches: PowerShell's case-insensitive
    # automatic $Matches variable is overwritten by every -match operation.
    for ($index = $urlMatches.Count - 1; $index -ge 0; $index--) {
        $candidate = $urlMatches[$index].Value.TrimEnd('.', ',', ';', '}', ']', ')')
        if ($candidate -notmatch '(?i)(?:getGachaLog|authkey(?:=|%3d))') {
            continue
        }
        try {
            return Resolve-CapturedGachaUrl -Url $candidate -RequestedGame $Game
        } catch {
            continue
        }
    }
    return $null
}

function Find-CapturedGachaUrl {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game,
        [string]$DiagnosticId = ""
    )

    $logs = @(Get-StandardGameLogs -Game $Game)
    $dataPaths = New-Object System.Collections.ArrayList
    $seenDataPaths = @{}
    $remainingBudget = 192MB
    Write-RunLog -Level Info -Event "sync.discovery.started" -DiagnosticId $DiagnosticId -Game $Game -Details ([ordered]@{
        logsSeen = $logs.Count
    })

    foreach ($log in $logs) {
        if ($remainingBudget -le 0) { break }
        $limit = [Math]::Min(8MB, $remainingBudget)
        try {
            $text = Read-BoundedFileSampleText -Path $log.FullName -MaximumBytes $limit
        } catch {
            Write-RunLog -Level Warning -Event "sync.discovery.log_read_failed" -DiagnosticId $DiagnosticId -Game $Game -Code $_.Exception.GetType().Name -Details ([ordered]@{
                fileRole = $log.Name
            })
            continue
        }
        $remainingBudget -= [Math]::Min([long]$log.Length, [long]$limit)

        $captured = Find-ValidGachaUrlInText -Text $text -Game $Game
        if ($null -ne $captured) {
            Write-RunLog -Level Info -Event "sync.discovery.matched" -DiagnosticId $DiagnosticId -Game $Game -Details ([ordered]@{
                sourceKind = "player_log"
                fileRole = $log.Name
                endpointClass = $captured.Uri.DnsSafeHost
            })
            return $captured
        }

        foreach ($dataPath in @(Get-ValidatedDataPathsFromLog -Text $text -Game $Game)) {
            if (-not $seenDataPaths.ContainsKey($dataPath)) {
                $seenDataPaths[$dataPath] = $true
                [void]$dataPaths.Add($dataPath)
            }
        }
    }

    foreach ($dataPath in @(Get-DefaultInstallDataPaths -Game $Game)) {
        if (-not $seenDataPaths.ContainsKey($dataPath)) {
            $seenDataPaths[$dataPath] = $true
            [void]$dataPaths.Add($dataPath)
        }
    }

    foreach ($dataPath in @($dataPaths.ToArray())) {
        $parentLeaf = [IO.Path]::GetFileName((Split-Path -Parent $dataPath).TrimEnd('\', '/'))
        $leaf = [IO.Path]::GetFileName($dataPath.TrimEnd('\', '/'))
        Write-RunLog -Level Debug -Event "sync.discovery.data_path" -DiagnosticId $DiagnosticId -Game $Game -Details ([ordered]@{
            location = "$parentLeaf\$leaf"
        })
    }

    $cacheFiles = @(Get-BoundedCacheCandidates -DataPaths @($dataPaths.ToArray()))
    Write-RunLog -Level Info -Event "sync.discovery.cache_candidates" -DiagnosticId $DiagnosticId -Game $Game -Details ([ordered]@{
        dataPathsSeen = $dataPaths.Count
        cacheFilesSeen = $cacheFiles.Count
    })
    foreach ($cacheFile in $cacheFiles) {
        if ($remainingBudget -le 0) { break }
        $perFileLimit = if ($cacheFile.Name -match '^data_[0-9]+$') { 32MB } else { 8MB }
        $limit = [Math]::Min($perFileLimit, $remainingBudget)
        try {
            $text = Read-BoundedFileTailText -Path $cacheFile.FullName -MaximumBytes $limit
        } catch {
            Write-RunLog -Level Warning -Event "sync.discovery.cache_read_failed" -DiagnosticId $DiagnosticId -Game $Game -Code $_.Exception.GetType().Name -Details ([ordered]@{
                fileRole = $cacheFile.Name
            })
            continue
        }
        $remainingBudget -= [Math]::Min([long]$cacheFile.Length, [long]$limit)
        $captured = Find-ValidGachaUrlInText -Text $text -Game $Game
        if ($null -ne $captured) {
            Write-RunLog -Level Info -Event "sync.discovery.matched" -DiagnosticId $DiagnosticId -Game $Game -Details ([ordered]@{
                sourceKind = "web_cache"
                fileRole = $cacheFile.Name
                endpointClass = $captured.Uri.DnsSafeHost
            })
            return $captured
        }
    }

    Write-RunLog -Level Warning -Event "sync.discovery.not_found" -DiagnosticId $DiagnosticId -Game $Game -Code "gacha_url_not_found" -Details ([ordered]@{
        logsSeen = $logs.Count
        dataPathsSeen = $dataPaths.Count
        cacheFilesSeen = $cacheFiles.Count
    })
    return $null
}

function Sync-OneGame {
    param(
        [Parameter(Mandatory = $true)]$Captured,
        [Parameter(Mandatory = $true)]$BaseArchive
    )

    $game = [string]$Captured.Game
    $known = @{}
    foreach ($account in @($BaseArchive.$game)) {
        foreach ($record in @($account.list)) {
            if (($game -eq "hk4e") -and
                [string]::IsNullOrWhiteSpace([string](Get-ObjectValue -Object $record -Name "item_id" -Default ""))) {
                # Re-fetch unresolved legacy records in the forced supported
                # language so a later sync can repair archives from any locale.
                continue
            }
            $known["$game|$([string]$account.uid)|$([string]$record.id)"] = $true
        }
    }
    $newKeys = @{}
    $accountLists = @{}
    $client = New-PrivateHttpClient
    $pageCount = 0
    $newCount = 0
    try {
        foreach ($pool in @(Get-GachaPools -Game $game)) {
            $endId = "0"
            $previousEndId = ""
            $useFallback = $false
            $hasFallback = [bool](Get-ObjectValue -Object $pool -Name "HasFallback" -Default $false)
            for ($page = 1; $page -le 1000; $page++) {
                $pageUri = New-GachaPageUri -Captured $Captured -PoolType $pool.Type -Page $page -EndId $endId -Fallback:$useFallback
                $data = Invoke-GachaPage -Client $client -Uri $pageUri -OptionalPool:([bool]$pool.Optional)
                if (($null -eq $data) -and $hasFallback -and (-not $useFallback)) {
                    $useFallback = $true
                    $pageUri = New-GachaPageUri -Captured $Captured -PoolType $pool.Type -Page $page -EndId $endId -Fallback
                    $data = Invoke-GachaPage -Client $client -Uri $pageUri -OptionalPool:([bool]$pool.Optional)
                }
                if ($null -eq $data) {
                    break
                }
                $items = @(Get-ObjectValue -Object $data -Name "list" -Default @())
                if (($items.Count -eq 0) -and $hasFallback -and (-not $useFallback)) {
                    $useFallback = $true
                    $pageUri = New-GachaPageUri -Captured $Captured -PoolType $pool.Type -Page $page -EndId $endId -Fallback
                    $data = Invoke-GachaPage -Client $client -Uri $pageUri -OptionalPool:([bool]$pool.Optional)
                    if ($null -eq $data) {
                        break
                    }
                    $items = @(Get-ObjectValue -Object $data -Name "list" -Default @())
                }
                $pageCount++
                if ($items.Count -eq 0) {
                    break
                }

                $pageHadNew = $false
                $lastId = ""
                foreach ($item in $items) {
                    $uid = [string](Get-ObjectValue -Object $item -Name "uid" -Default "")
                    $id = [string](Get-ObjectValue -Object $item -Name "id" -Default "")
                    if ([string]::IsNullOrWhiteSpace($uid) -or [string]::IsNullOrWhiteSpace($id)) {
                        Throw-PublicError -Status 502 -Code "invalid_upstream_record" -Message "官方抽卡服務回傳了不完整的紀錄。"
                    }
                    $lastId = $id
                    $key = "$game|$uid|$id"
                    if ($known.ContainsKey($key) -or $newKeys.ContainsKey($key)) {
                        continue
                    }

                    $record = Convert-ApiItemToRecord -Item $item -Game $game -PoolType ([string]$pool.Type)
                    if (-not $accountLists.ContainsKey($uid)) {
                        $accountLists[$uid] = New-Object System.Collections.ArrayList
                    }
                    [void]$accountLists[$uid].Add($record)
                    $newKeys[$key] = $true
                    $newCount++
                    $pageHadNew = $true
                    if ($newCount -gt 100000) {
                        Throw-PublicError -Status 413 -Code "sync_too_large" -Message "本次同步紀錄超過安全上限，請先匯入既有備份再重試。"
                    }
                }

                if (-not $pageHadNew) {
                    break
                }
                if ([string]::IsNullOrWhiteSpace($lastId) -or ($lastId -eq $previousEndId)) {
                    break
                }
                $previousEndId = $lastId
                $endId = $lastId
                if ($items.Count -lt 20) {
                    break
                }
                Start-Sleep -Milliseconds 120
            }
        }
    } finally {
        $client.Dispose()
    }

    $incoming = New-EmptyArchive
    $accounts = New-Object System.Collections.ArrayList
    $timezone = Get-RegionTimezone -Region ([string]$Captured.Region)
    $archiveLanguage = [string]$Captured.Lang
    if ($game -eq "hk4e") {
        $archiveLanguage = if ($Captured.Uri.DnsSafeHost.EndsWith(".mihoyo.com", [StringComparison]::OrdinalIgnoreCase)) { "zh-cn" } else { "zh-tw" }
    }
    foreach ($uid in @($accountLists.Keys | Sort-Object)) {
        [void]$accounts.Add([pscustomobject][ordered]@{
            uid = [string]$uid
            timezone = $timezone
            lang = $archiveLanguage
            list = @(Sort-RecordList -Records @($accountLists[$uid].ToArray()))
        })
    }
    $incoming.$game = @($accounts.ToArray())
    return [pscustomobject][ordered]@{
        Archive = $incoming
        Game = $game
        NewRecords = $newCount
        Pages = $pageCount
    }
}

function Invoke-ArchiveSync {
    param(
        [Parameter(Mandatory = $true)]$Body,
        [Parameter(Mandatory = $true)]$BaseArchive,
        [string]$DiagnosticId = ""
    )

    $requestedGame = [string](Get-ObjectValue -Object $Body -Name "game" -Default "")
    if ((-not [string]::IsNullOrWhiteSpace($requestedGame)) -and
        ($requestedGame -notin @("hk4e", "hkrpg", "nap"))) {
        Throw-PublicError -Status 400 -Code "invalid_game" -Message "game 必須是 hk4e、hkrpg 或 nap。"
    }

    $urlValue = Get-ObjectValue -Object $Body -Name "url" -Default ""
    if (($null -ne $urlValue) -and (-not ($urlValue -is [string]))) {
        Throw-PublicError -Status 400 -Code "invalid_gacha_url" -Message "url 必須是文字。"
    }
    $url = [string]$urlValue
    $manualMode = -not [string]::IsNullOrWhiteSpace($url)
    $allGameAutomaticMode = (-not $manualMode) -and [string]::IsNullOrWhiteSpace($requestedGame)

    $capturedItems = New-Object System.Collections.ArrayList
    $resultByGame = @{}
    $games = @("hk4e", "hkrpg", "nap")
    Write-RunLog -Level Info -Event "sync.started" -DiagnosticId $DiagnosticId -Details ([ordered]@{
        mode = if ($manualMode) { "manual" } elseif ($allGameAutomaticMode) { "automatic_all" } else { "automatic_one" }
        requestedGame = if ([string]::IsNullOrWhiteSpace($requestedGame)) { "all" } else { $requestedGame }
    })
    if ($manualMode) {
        [void]$capturedItems.Add((Resolve-CapturedGachaUrl -Url $url -RequestedGame $requestedGame))
    } else {
        if (-not [string]::IsNullOrWhiteSpace($requestedGame)) {
            $games = @($requestedGame)
        }
        foreach ($game in $games) {
            try {
                $captured = Find-CapturedGachaUrl -Game $game -DiagnosticId $DiagnosticId
            } catch {
                $scanError = Get-PublicErrorInfo -ErrorRecord $_
                $resultByGame[$game] = [pscustomobject][ordered]@{
                    game = $game
                    status = "scan_failed"
                    added = 0
                    pages = 0
                    error = [pscustomobject][ordered]@{
                        code = [string]$scanError.Code
                        message = [string]$scanError.Message
                    }
                }
                Write-RunLog -Level Warning -Event "sync.discovery.failed" -DiagnosticId $DiagnosticId -Game $game -Code $scanError.Code -Message $scanError.Message
                $captured = $null
            }
            if ($null -ne $captured) {
                [void]$capturedItems.Add($captured)
            } elseif (-not $resultByGame.ContainsKey($game)) {
                $resultByGame[$game] = [pscustomobject][ordered]@{
                    game = $game
                    status = "not_found"
                    added = 0
                    pages = 0
                }
            }
        }
        if ($capturedItems.Count -eq 0) {
            Write-RunLog -Level Warning -Event "sync.failed" -DiagnosticId $DiagnosticId -Code "gacha_url_not_found" -Message "No usable captured URL was discovered."
            Throw-PublicError -Status 404 -Code "gacha_url_not_found" -Message "未在標準遊戲紀錄／快取位置找到可用網址；請在遊戲內開啟抽卡紀錄頁後立即重試，或手動貼上網址。"
        }
    }

    $working = $BaseArchive
    $successfulSyncs = 0
    $firstFailure = $null
    foreach ($captured in $capturedItems) {
        $capturedGame = [string]$captured.Game
        try {
            $sync = Sync-OneGame -Captured $captured -BaseArchive $working
            $merge = Merge-UigfArchives -Base $working -Incoming $sync.Archive
            $working = $merge.Archive
            $successfulSyncs++
            $resultByGame[$capturedGame] = [pscustomobject][ordered]@{
                game = [string]$sync.Game
                status = "synced"
                added = [int]$merge.Added
                pages = [int]$sync.Pages
            }
            Write-RunLog -Level Info -Event "sync.game.completed" -DiagnosticId $DiagnosticId -Game $capturedGame -Details ([ordered]@{
                added = [int]$merge.Added
                pages = [int]$sync.Pages
            })
        } catch {
            $syncError = Get-PublicErrorInfo -ErrorRecord $_
            if ($null -eq $firstFailure) { $firstFailure = $syncError }
            Write-RunLog -Level Warning -Event "sync.game.failed" -DiagnosticId $DiagnosticId -Game $capturedGame -Code $syncError.Code -Message $syncError.Message
            if (-not $allGameAutomaticMode) {
                throw
            }
            $resultByGame[$capturedGame] = [pscustomobject][ordered]@{
                game = $capturedGame
                status = "failed"
                added = 0
                pages = 0
                error = [pscustomobject][ordered]@{
                    code = [string]$syncError.Code
                    message = [string]$syncError.Message
                }
            }
        }
    }

    if (($successfulSyncs -eq 0) -and ($null -ne $firstFailure)) {
        Throw-PublicError -Status ([int]$firstFailure.Status) -Code ([string]$firstFailure.Code) -Message ([string]$firstFailure.Message)
    }

    $resultItems = New-Object System.Collections.ArrayList
    $resultOrder = if ($manualMode) { @($capturedItems | ForEach-Object { [string]$_.Game }) } else { $games }
    foreach ($game in $resultOrder) {
        if ($resultByGame.ContainsKey($game)) {
            [void]$resultItems.Add($resultByGame[$game])
        }
    }

    $script:LastSyncAt = [DateTime]::UtcNow
    Write-RunLog -Level Info -Event "sync.completed" -DiagnosticId $DiagnosticId -Details ([ordered]@{
        gamesSucceeded = $successfulSyncs
        gamesReported = $resultItems.Count
    })

    return [pscustomobject][ordered]@{
        Archive = $working
        Results = @($resultItems.ToArray())
        DiagnosticId = $DiagnosticId
    }
}

function Handle-ApiRequest {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Method
    )

    if (($Method -eq "GET") -and ($Path -eq "/api/status")) {
        Write-JsonResponse -Context $Context -Value ([pscustomobject][ordered]@{
            ok = $true
            service = $script:ServiceName
            serviceVersion = $script:ServiceVersion
            uigfVersion = $script:UigfVersion
            bind = "$($script:BindAddress):$($script:Port)"
            startedAt = $script:StartedAt.ToString("o")
            staticReady = (Test-Path -LiteralPath $script:StaticRoot -PathType Container)
            diagnostics = [pscustomobject][ordered]@{
                enabled = $true
                writeHealthy = [bool]$script:LogHealthy
                lastEventAt = if ($null -eq $script:LastLogEventAt) { $null } else { $script:LastLogEventAt.ToString("o") }
                lastSyncAt = if ($null -eq $script:LastSyncAt) { $null } else { $script:LastSyncAt.ToString("o") }
                lastError = if ([string]::IsNullOrWhiteSpace($script:LastErrorCode)) {
                    $null
                } else {
                    [pscustomobject][ordered]@{
                        code = $script:LastErrorCode
                        diagnosticId = $script:LastDiagnosticId
                    }
                }
            }
            archive = Get-ArchiveStatusStatistics
        })
        return
    }

    if (($Method -eq "GET") -and ($Path -eq "/api/diagnostics/download")) {
        Test-RequestOrigin -Request $Context.Request
        $bytes = Get-DiagnosticLogBytes
        Write-ResponseBytes -Context $Context -Status 200 -ContentType "application/x-ndjson; charset=utf-8" -Bytes $bytes -FileName "StarDustArchive-diagnostics.jsonl" -NoStore
        return
    }

    if (($Method -eq "GET") -and ($Path -eq "/api/archive")) {
        Write-JsonResponse -Context $Context -Value (Read-Archive)
        return
    }

    if (($Method -eq "POST") -and ($Path -eq "/api/diagnostics/client-error")) {
        Test-RequestOrigin -Request $Context.Request
        $body = Read-RequestJson -Request $Context.Request -MaximumBytes $script:MaxClientDiagnosticBytes
        $code = [string](Get-ObjectValue -Object $body -Name "code" -Default "client_error")
        if ($code -notmatch '^[a-z0-9_.-]{1,64}$') { $code = "client_error" }
        $message = [string](Get-ObjectValue -Object $body -Name "message" -Default "WebView client error")
        $clientContext = [string](Get-ObjectValue -Object $body -Name "context" -Default "ui")
        Write-RunLog -Level Warning -Event "client.error" -DiagnosticId ([string]$Context.DiagnosticId) -Code $code -Message $message -Details ([ordered]@{
            context = $clientContext
        })
        Write-JsonResponse -Context $Context -Value ([pscustomobject][ordered]@{
            ok = $true
            diagnosticId = [string]$Context.DiagnosticId
        })
        return
    }

    if (($Method -eq "POST") -and ($Path -eq "/api/import")) {
        Test-RequestOrigin -Request $Context.Request
        $body = Read-RequestJson -Request $Context.Request -MaximumBytes $script:MaxImportBytes
        $document = Get-ImportDocument -Body $body
        $incoming = ConvertTo-NormalizedArchive -Document $document
        $incomingRepair = Repair-GenshinItemIds -Archive $incoming
        if ([int]$incomingRepair.Unresolved -gt 0) {
            Throw-PublicError -Status 409 -Code "unresolved_item_id" -Message "匯入檔含有尚未收錄於離線索引的原神項目；請先更新星塵檔案。"
        }
        $incoming = $incomingRepair.Archive
        $base = Read-Archive
        $merge = Merge-UigfArchives -Base $base -Incoming $incoming
        Save-Archive -Archive $merge.Archive
        Write-RunLog -Level Info -Event "archive.import.completed" -DiagnosticId ([string]$Context.DiagnosticId) -Details ([ordered]@{
            added = [int]$merge.Added
            total = [int]$merge.Total
        })
        Write-JsonResponse -Context $Context -Value ([pscustomobject][ordered]@{
            ok = $true
            added = [int]$merge.Added
            addedByGame = $merge.AddedByGame
            total = [int]$merge.Total
            archive = Get-ArchiveStatistics -Archive $merge.Archive
        })
        return
    }

    if (($Method -eq "POST") -and ($Path -eq "/api/sync")) {
        Test-RequestOrigin -Request $Context.Request
        $body = Read-RequestJson -Request $Context.Request -MaximumBytes $script:MaxSyncBodyBytes
        $base = Read-Archive
        $sync = Invoke-ArchiveSync -Body $body -BaseArchive $base -DiagnosticId ([string]$Context.DiagnosticId)
        Save-Archive -Archive $sync.Archive
        $added = 0
        foreach ($item in @($sync.Results)) {
            $added += [int]$item.added
        }
        Write-JsonResponse -Context $Context -Value ([pscustomobject][ordered]@{
            ok = $true
            diagnosticId = [string]$sync.DiagnosticId
            added = $added
            results = $sync.Results
            archive = Get-ArchiveStatistics -Archive $sync.Archive
        })
        return
    }

    if (($Method -eq "GET") -and ($Path -eq "/api/export/uigf")) {
        $archive = Read-Archive
        Assert-ArchiveExportable -Archive $archive
        $archive.info.export_timestamp = [string](Get-UnixTimestamp)
        $archive.info.export_app = $script:ServiceName
        $archive.info.export_app_version = $script:ServiceVersion
        $archive.info.version = $script:UigfVersion
        $json = $archive | ConvertTo-Json -Depth 32
        $bytes = $script:Utf8NoBom.GetBytes($json)
        $fileName = "StarDustArchive-UIGF-v4.2-$([DateTime]::Now.ToString('yyyyMMdd-HHmmss')).json"
        Write-ResponseBytes -Context $Context -Status 200 -ContentType "application/json; charset=utf-8" -Bytes $bytes -FileName $fileName -NoStore
        return
    }

    if (($Method -eq "GET") -and ($Path -eq "/api/export/csv")) {
        $bytes = Convert-ArchiveToCsvBytes -Archive (Read-Archive)
        $fileName = "StarDustArchive-$([DateTime]::Now.ToString('yyyyMMdd-HHmmss')).csv"
        Write-ResponseBytes -Context $Context -Status 200 -ContentType "text/csv; charset=utf-8" -Bytes $bytes -FileName $fileName -NoStore
        return
    }

    if (($Method -eq "POST") -and ($Path -eq "/api/shutdown")) {
        Test-RequestOrigin -Request $Context.Request
        Write-RunLog -Level Info -Event "service.stopping" -DiagnosticId ([string]$Context.DiagnosticId)
        Write-JsonResponse -Context $Context -Value ([pscustomobject][ordered]@{
            ok = $true
            message = "本機服務正在停止。"
        })
        $script:Running = $false
        return
    }

    Throw-PublicError -Status 404 -Code "api_not_found" -Message "找不到要求的 API。"
}

function Handle-Request {
    param([Parameter(Mandatory = $true)]$Context)

    try {
        $remote = $Context.Request.RemoteEndPoint
        if (($null -eq $remote) -or (-not [Net.IPAddress]::IsLoopback($remote.Address))) {
            Throw-PublicError -Status 403 -Code "loopback_only" -Message "此服務只接受本機連線。"
        }

        $method = $Context.Request.HttpMethod.ToUpperInvariant()
        $path = $Context.Request.Url.AbsolutePath
        if ($path.StartsWith("/api/", [StringComparison]::OrdinalIgnoreCase)) {
            Handle-ApiRequest -Context $Context -Path $path -Method $method
            return
        }

        if ($method -notin @("GET", "HEAD")) {
            Throw-PublicError -Status 405 -Code "method_not_allowed" -Message "此頁面不接受該 HTTP 方法。"
        }
        Write-StaticFile -Context $Context -Path $path
    } catch {
        $info = Get-PublicErrorInfo -ErrorRecord $_
        Write-ErrorResponse -Context $Context -Info $info
    }
}

function Start-StarDustArchiveService {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Write-RunLog -Level Info -Event "service.starting" -Details ([ordered]@{
        version = $script:ServiceVersion
        bind = "$($script:BindAddress):$($script:Port)"
    })
    Initialize-ArchiveStore

    $listener = New-Object Net.Sockets.TcpListener -ArgumentList ([Net.IPAddress]::Parse($script:BindAddress)), $script:Port
    $listener.Server.ExclusiveAddressUse = $true
    try {
        $listener.Start(16)
    } catch {
        Write-RunLog -Level Error -Event "listener.bind_failed" -Code "listen_failed" -Message $_.Exception.Message
        Throw-PublicError -Status 500 -Code "listen_failed" -Message "無法啟動 127.0.0.1:27183；請確認連接埠未被占用，或以系統管理員身分執行一次。"
    }

    Write-RunLog -Level Info -Event "service.started" -Details ([ordered]@{
        staticReady = (Test-Path -LiteralPath $script:StaticRoot -PathType Container)
    })

    Write-Host ""
    Write-Host "星塵檔案已啟動：$($script:Prefix)" -ForegroundColor Cyan
    Write-Host "資料只儲存在 local\data\archive.json；關閉此視窗即可停止服務。" -ForegroundColor DarkGray
    Write-Host "診斷日誌：local\data\logs\service.jsonl（不含 AuthKey／完整網址）" -ForegroundColor DarkGray
    if (-not (Test-Path -LiteralPath $script:StaticRoot -PathType Container)) {
        Write-Warning "尚未找到 release\app；API 可用，但介面要在前端發行建置完成後顯示。"
        Write-RunLog -Level Warning -Event "static.missing" -Code "static_missing"
    }
    Write-Host ""

    if (-not $NoBrowser) {
        try {
            $browserStart = New-Object Diagnostics.ProcessStartInfo
            $browserStart.FileName = $script:Prefix
            $browserStart.UseShellExecute = $true
            [void][Diagnostics.Process]::Start($browserStart)
        } catch {
            Write-Warning "無法自動開啟瀏覽器；請手動開啟 $($script:Prefix)"
            Write-RunLog -Level Warning -Event "browser.open_failed" -Code $_.Exception.GetType().Name -Message $_.Exception.Message
        }
    }

    try {
        while ($script:Running) {
            $client = $null
            $stream = $null
            $context = $null
            try {
                $client = $listener.AcceptTcpClient()
                $client.NoDelay = $true
                $client.ReceiveTimeout = 15000
                $client.SendTimeout = 30000
                $stream = $client.GetStream()
                $context = Read-TcpHttpContext -Client $client -Stream $stream
                Handle-Request -Context $context
            } catch {
                $info = Get-PublicErrorInfo -ErrorRecord $_
                if ($null -eq $context) {
                    $context = [pscustomobject][ordered]@{
                        Client = $client
                        Stream = $stream
                        ResponseSent = $false
                        DiagnosticId = New-DiagnosticId
                        Request = [pscustomobject]@{ HttpMethod = "GET" }
                    }
                }
                if (($null -ne $stream) -and (-not $context.ResponseSent)) {
                    Write-ErrorResponse -Context $context -Info $info
                } else {
                    Close-HttpContext -Context $context
                }
            }
        }
    } finally {
        $listener.Stop()
        Write-RunLog -Level Info -Event "service.stopped"
    }
}

try {
    Start-StarDustArchiveService
} catch {
    $public = Get-PublicErrorInfo -ErrorRecord $_
    Write-RunLog -Level Error -Event "service.crashed" -Code $public.Code -Message $public.Message
    Write-Error $public.Message
    exit 1
}
