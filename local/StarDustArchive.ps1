#requires -Version 5.1

[CmdletBinding()]
param(
    [switch]$NoBrowser
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$script:ServiceName = "StarDustArchive"
$script:ServiceVersion = "1.5.0"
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
$script:PreviousArchivePath = [IO.Path]::GetFullPath((Join-Path $script:DataRoot "archive.previous.json"))
$script:ArchiveSealPath = [IO.Path]::GetFullPath((Join-Path $script:DataRoot "archive.seal"))
$script:ItemIndexPath = [IO.Path]::GetFullPath((Join-Path $script:ScriptRoot "metadata\item-index.json"))
$script:ItemIndexUpdatePath = [IO.Path]::GetFullPath((Join-Path $script:DataRoot "item-index.json"))
$script:ItemImagePath = [IO.Path]::GetFullPath((Join-Path $script:ScriptRoot "metadata\item-images.zip"))
$script:ItemImageUpdatePath = [IO.Path]::GetFullPath((Join-Path $script:DataRoot "item-images.zip"))
# The program is released there as v1.2.3 and the item index as data-2026.12.24.
$script:ReleaseRepository = "kaihuang1122/stardust-gacha-archive"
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
$script:ItemIndex = $null
$script:ItemImages = $null
$script:GenshinItemMap = $null
$script:ItemDetails = $null
$script:ReleaseRequest = $null
$script:ReleaseCheck = [pscustomobject]@{ CheckedAt = $null; Error = $null; Program = ""; ItemIndex = $null }
$script:RepairWarningLogged = $false
$script:ArchiveStatisticsCache = $null
$script:ArchiveCache = $null
$script:ArchiveRecovery = $null
$script:SyncClient = $null
$script:LinkAccounts = @{}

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

function Write-InternalErrorLog {
    param(
        [Parameter(Mandatory = $true)]$ErrorRecord,
        [Parameter(Mandatory = $true)][string]$Operation,
        [string]$DiagnosticId = "",
        [string]$Game = ""
    )

    # Public errors already carry a specific code. Everything else reaches the
    # user as a generic internal_error, so its type and location must be logged;
    # otherwise a crash looks exactly like "no link found".
    if ((Get-PublicErrorInfo -ErrorRecord $ErrorRecord).Code -ne "internal_error") { return }
    Write-RunLog -Level Error -Event "internal.exception" -DiagnosticId $DiagnosticId -Game $Game -Code $ErrorRecord.Exception.GetType().Name -Message $ErrorRecord.Exception.Message -Details ([ordered]@{
        operation = $Operation
        stack = [string]$ErrorRecord.ScriptStackTrace
    })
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

    # The property indexer is already case-insensitive. Filtering the collection
    # through Where-Object here made loading a few thousand records take seconds.
    $property = $Object.PSObject.Properties[$Name]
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

function Read-ItemIndexFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    $file = Get-Item -LiteralPath $Path
    if (($file.Length -le 0) -or ($file.Length -gt 4MB)) { throw "Unexpected item index size." }
    $strictUtf8 = New-Object Text.UTF8Encoding -ArgumentList $false, $true
    $document = $strictUtf8.GetString([IO.File]::ReadAllBytes($Path)) | ConvertFrom-Json
    if ([int](Get-ObjectValue -Object $document -Name "schemaVersion" -Default 0) -ne 1) {
        throw "Unsupported item index schema."
    }
    $version = [string](Get-ObjectValue -Object $document -Name "version" -Default "")
    if ($version -notmatch '^\d{4}\.\d{1,2}\.\d{1,2}(?:\.\d{1,4})?$') { throw "Invalid item index version." }
    return [pscustomobject]@{
        Path = $Path
        Version = $version
        Document = $document
    }
}

function Get-ItemIndex {
    if ($null -ne $script:ItemIndex) { return $script:ItemIndex }

    if (-not (Test-Path -LiteralPath $script:ItemIndexPath -PathType Leaf)) {
        Throw-PublicError -Status 500 -Code "item_index_missing" -Message "道具索引遺失，請重新解壓縮完整發行包。"
    }
    try {
        $index = Read-ItemIndexFile -Path $script:ItemIndexPath
    } catch {
        Write-InternalErrorLog -ErrorRecord $_ -Operation "item_index"
        Throw-PublicError -Status 500 -Code "item_index_invalid" -Message "道具索引無法讀取，請重新解壓縮完整發行包。"
    }

    # A downloaded index only counts while it is newer than the one in the package.
    if (Test-Path -LiteralPath $script:ItemIndexUpdatePath -PathType Leaf) {
        try {
            $update = Read-ItemIndexFile -Path $script:ItemIndexUpdatePath
            if ([Version]$update.Version -gt [Version]$index.Version) { $index = $update }
        } catch {
            Write-InternalErrorLog -ErrorRecord $_ -Operation "item_index_update"
        }
    }
    $script:ItemIndex = $index
    return $script:ItemIndex
}

function Read-ItemImageFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    # The pictures stay in memory, so an update can replace the file at any time.
    [void][Reflection.Assembly]::LoadWithPartialName("System.IO.Compression")
    $stream = New-Object IO.MemoryStream -ArgumentList (,[IO.File]::ReadAllBytes($Path))
    $archive = New-Object IO.Compression.ZipArchive -ArgumentList $stream
    $images = @{}
    foreach ($entry in $archive.Entries) {
        $name = [regex]::Match($entry.FullName, '^(hk4e|hkrpg|nap)/(\d{4,8})\.(?:avif|png|webp)$')
        if ($name.Success) { $images["$($name.Groups[1].Value)|$($name.Groups[2].Value)"] = $entry }
    }
    if ($images.Count -lt 500) { throw "The item pictures are incomplete." }
    return $images
}

function Get-ItemImages {
    if ($null -ne $script:ItemImages) { return $script:ItemImages }

    # Downloaded pictures came with a downloaded index and count as long as it does.
    $paths = @($script:ItemImagePath)
    if ((Get-ItemIndex).Path -eq $script:ItemIndexUpdatePath) {
        $paths = @($script:ItemImageUpdatePath, $script:ItemImagePath)
    } elseif (Test-Path -LiteralPath $script:ItemImageUpdatePath -PathType Leaf) {
        Remove-Item -LiteralPath $script:ItemImageUpdatePath -Force -ErrorAction SilentlyContinue
    }
    $images = @{}
    foreach ($path in $paths) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try {
            $images = Read-ItemImageFile -Path $path
            break
        } catch {
            # The page does without pictures; nothing else depends on them.
            Write-InternalErrorLog -ErrorRecord $_ -Operation "item_images"
        }
    }
    $script:ItemImages = $images
    return $script:ItemImages
}

function ConvertTo-GenshinItemMap {
    param([Parameter(Mandatory = $true)]$Document)

    $map = @{}
    foreach ($entry in @((Get-ObjectValue -Object $Document -Name "genshinNames" -Default @()))) {
        if (($null -eq $entry) -or (@($entry).Count -lt 2)) { throw "Invalid item index entry." }
        $itemId = [string]$entry[0]
        if ($itemId -notmatch '^[0-9]+$') { throw "Invalid item id." }
        foreach ($name in @($entry[1])) {
            $key = ConvertTo-GenshinNameKey -Name $name
            if ([string]::IsNullOrWhiteSpace($key)) { continue }
            if ($map.ContainsKey($key) -and (-not [string]::Equals([string]$map[$key], $itemId, [StringComparison]::Ordinal))) {
                throw "Ambiguous item name."
            }
            $map[$key] = $itemId
        }
    }
    if ($map.Count -lt 1000) { throw "The item index holds too few names." }
    return $map
}

function ConvertTo-ItemDetails {
    param([Parameter(Mandatory = $true)]$Document)

    $details = @{}
    foreach ($game in @("hk4e", "hkrpg", "nap")) {
        foreach ($category in @($Document.games.$game)) {
            foreach ($item in @($category.items)) {
                $details["$game|$($item[0])"] = [pscustomobject]@{
                    Name = [string]$item[2]
                    Type = [string]$category.type
                    Rank = [string]$item[1]
                }
            }
        }
    }
    if ($details.Count -lt 500) { throw "The item index holds too few items." }
    return $details
}

function Get-GenshinItemMap {
    if ($null -eq $script:GenshinItemMap) {
        $index = Get-ItemIndex
        try {
            $script:GenshinItemMap = ConvertTo-GenshinItemMap -Document $index.Document
        } catch {
            Write-InternalErrorLog -ErrorRecord $_ -Operation "item_index"
            Throw-PublicError -Status 500 -Code "item_index_invalid" -Message "道具索引無法讀取，請重新解壓縮完整發行包。"
        }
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

function Start-ReleaseCheck {
    # GitHub can be slow or out of reach. The answer is collected later, so this
    # single thread stays free for the page.
    if ($null -ne $script:ReleaseRequest) { return }
    $client = New-PrivateHttpClient -Release
    $script:ReleaseRequest = [pscustomobject]@{
        Client = $client
        Task = $client.GetAsync("https://api.github.com/repos/$($script:ReleaseRepository)/releases?per_page=100")
    }
}

function Find-NewestRelease {
    param(
        [object[]]$Releases,
        [Parameter(Mandatory = $true)][string]$TagPattern
    )

    # GitHub sorts releases by the date of their commit, not by version.
    $newest = $null
    foreach ($release in $Releases) {
        $tag = [regex]::Match([string]$release.tag_name, $TagPattern)
        if ((-not $tag.Success) -or $release.draft -or $release.prerelease) { continue }
        $version = $tag.Groups[1].Value
        if (($null -eq $newest) -or ([Version]$version -gt [Version]$newest.Version)) {
            $newest = [pscustomobject]@{ Version = $version; Assets = @($release.assets) }
        }
    }
    return $newest
}

function Complete-ReleaseCheck {
    $request = $script:ReleaseRequest
    if (($null -eq $request) -or (-not $request.Task.IsCompleted)) { return }

    $script:ReleaseRequest = $null
    $check = $script:ReleaseCheck
    $check.CheckedAt = [DateTime]::UtcNow
    $check.Error = $null
    try {
        $response = $request.Task.GetAwaiter().GetResult()
        $status = [int]$response.StatusCode
        if ($status -eq 404) {
            Throw-PublicError -Status 502 -Code "releases_not_found" -Message "找不到星塵檔案的發布頁面，可能還沒有公開。"
        }
        if ($status -in @(403, 429)) {
            Throw-PublicError -Status 502 -Code "releases_rate_limited" -Message "GitHub 暫時限制了查詢次數，請過一小時再試。"
        }
        if ($status -ne 200) { throw "Unexpected status $status." }
        $releases = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json

        $program = Find-NewestRelease -Releases $releases -TagPattern '^v(\d{1,4}\.\d{1,4}\.\d{1,4})$'
        $check.Program = if ($null -eq $program) { "" } else { $program.Version }
        $check.ItemIndex = $null
        $data = Find-NewestRelease -Releases $releases -TagPattern '^data-(\d{4}\.\d{1,2}\.\d{1,2}(?:\.\d{1,4})?)$'
        if ($null -ne $data) {
            $digests = @{}
            foreach ($asset in $data.Assets) {
                $digest = [regex]::Match([string]$asset.digest, '^sha256:([0-9a-f]{64})$')
                if ($digest.Success) { $digests[[string]$asset.name] = $digest.Groups[1].Value }
            }
            if ($digests.ContainsKey("item-index.json")) {
                $check.ItemIndex = [pscustomobject]@{
                    Version = $data.Version
                    Sha256 = $digests["item-index.json"]
                    ImagesSha256 = [string]$digests["item-images.zip"]
                }
            }
        }
        Write-RunLog -Level Info -Event "releases.checked" -Details ([ordered]@{
            newestProgram = $check.Program
            newestItemIndex = if ($null -eq $check.ItemIndex) { "" } else { $check.ItemIndex.Version }
        })
    } catch {
        # What an earlier check found stays available.
        Write-InternalErrorLog -ErrorRecord $_ -Operation "release_check"
        $info = Get-PublicErrorInfo -ErrorRecord $_
        if ($info.Code -eq "internal_error") {
            $info = [pscustomobject]@{ Code = "releases_unreachable"; Message = "無法連線到 GitHub 檢查更新，請檢查網路後再試。" }
        }
        Write-RunLog -Level Warning -Event "releases.check_failed" -Code $info.Code
        $check.Error = [pscustomobject][ordered]@{ code = $info.Code; message = $info.Message }
    } finally {
        $request.Client.Dispose()
    }
}

function Get-UpdateStatus {
    Complete-ReleaseCheck
    $check = $script:ReleaseCheck
    $program = $null
    if ($check.Program -and ([Version]$check.Program -gt [Version]$script:ServiceVersion)) {
        $program = [pscustomobject][ordered]@{
            version = $check.Program
            url = "https://github.com/$($script:ReleaseRepository)/releases/tag/v$($check.Program)"
        }
    }
    $itemIndex = $null
    if (($null -ne $check.ItemIndex) -and ([Version]$check.ItemIndex.Version -gt [Version](Get-ItemIndex).Version)) {
        $itemIndex = [pscustomobject]@{ version = $check.ItemIndex.Version }
    }
    return [pscustomobject][ordered]@{
        checking = ($null -ne $script:ReleaseRequest)
        checkedAt = if ($null -eq $check.CheckedAt) { $null } else { $check.CheckedAt.ToString("o") }
        error = $check.Error
        program = $program
        itemIndex = $itemIndex
    }
}

function Get-ReleaseFile {
    param(
        [Parameter(Mandatory = $true)]$Client,
        [Parameter(Mandatory = $true)][string]$Version,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Sha256
    )

    $response = Wait-HttpTask -Task $Client.GetAsync("https://github.com/$($script:ReleaseRepository)/releases/download/data-$Version/$Name")
    if ([int]$response.StatusCode -ne 200) { throw "Unexpected status $([int]$response.StatusCode)." }
    $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
    if ((Get-Sha256 -Bytes $bytes) -ne $Sha256) { throw "$Name does not match its checksum." }
    return ,$bytes
}

function Update-ItemIndex {
    param([string]$DiagnosticId = "")

    $available = (Get-UpdateStatus).itemIndex
    if ($null -eq $available) {
        Throw-PublicError -Status 409 -Code "item_index_current" -Message "目前沒有更新的道具索引，請先檢查更新。"
    }
    $release = $script:ReleaseCheck.ItemIndex
    $before = (ConvertTo-ItemDetails -Document (Get-ItemIndex).Document).Count
    $imagesBefore = (Get-ItemImages).Count
    $imagesAdded = 0
    $temporaryPath = "$($script:ItemIndexUpdatePath).tmp"
    $temporaryImagePath = "$($script:ItemImageUpdatePath).tmp"
    # The pictures are a few megabytes, which takes a while on a slow connection.
    $client = New-PrivateHttpClient -Release -TimeoutSeconds 120
    try {
        # Read the files exactly as the next start will, before they replace anything.
        [void][IO.Directory]::CreateDirectory($script:DataRoot)
        [IO.File]::WriteAllBytes($temporaryPath, (Get-ReleaseFile -Client $client -Version $available.version -Name "item-index.json" -Sha256 $release.Sha256))
        $index = Read-ItemIndexFile -Path $temporaryPath
        if ($index.Version -ne $available.version) { throw "The download holds another version." }
        [void](ConvertTo-GenshinItemMap -Document $index.Document)
        $added = (ConvertTo-ItemDetails -Document $index.Document).Count - $before
        if ($release.ImagesSha256) {
            [IO.File]::WriteAllBytes($temporaryImagePath, (Get-ReleaseFile -Client $client -Version $available.version -Name "item-images.zip" -Sha256 $release.ImagesSha256))
            $imagesAdded = (Read-ItemImageFile -Path $temporaryImagePath).Count - $imagesBefore
            Move-Item -LiteralPath $temporaryImagePath -Destination $script:ItemImageUpdatePath -Force
        }
        # The index comes last. Without it the pictures are ignored, so an update
        # that stops here changes nothing and can simply be repeated.
        Move-Item -LiteralPath $temporaryPath -Destination $script:ItemIndexUpdatePath -Force
    } catch {
        Write-InternalErrorLog -ErrorRecord $_ -Operation "item_index_download" -DiagnosticId $DiagnosticId
        Throw-PublicError -Status 502 -Code "item_index_update_failed" -Message "無法更新道具索引，請檢查網路後再試。原有索引沒有變動。"
    } finally {
        $client.Dispose()
        foreach ($path in @($temporaryPath, $temporaryImagePath)) {
            if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
        }
    }

    # Read everything again, so stored records that lacked an id get it right away.
    $script:ItemIndex = $null
    $script:ItemImages = $null
    $script:GenshinItemMap = $null
    $script:ItemDetails = $null
    $script:ArchiveCache = $null
    $script:RepairWarningLogged = $false
    $unresolved = 0
    foreach ($account in @((Read-Archive).hk4e)) {
        foreach ($record in @($account.list)) {
            if ([string]::IsNullOrWhiteSpace([string]$record.item_id)) { $unresolved++ }
        }
    }
    Write-RunLog -Level Info -Event "item_index.updated" -DiagnosticId $DiagnosticId -Details ([ordered]@{
        version = $available.version
        added = $added
        images = $imagesAdded
        unresolved = $unresolved
    })
    return [pscustomobject][ordered]@{
        ok = $true
        version = $available.version
        added = $added
        images = $imagesAdded
        unresolved = $unresolved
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

function ConvertTo-NapPoolType {
    param([string]$Type)

    # ZZZ's history page also uses these longer codes for the same pools.
    switch ($Type) {
        "1001" { return "1" }
        "2001" { return "2" }
        "3001" { return "3" }
        "5001" { return "5" }
        "12001" { return "102" }
        "13001" { return "103" }
        default { return $Type }
    }
}

function Get-ItemDetails {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game,
        [AllowEmptyString()][string]$ItemId
    )

    # UIGF only requires ids, and some tools export nothing else. The item index
    # supplies the category, rarity and name of such records.
    if ($null -eq $script:ItemDetails) {
        $details = @{}
        try {
            $details = ConvertTo-ItemDetails -Document (Get-ItemIndex).Document
        } catch {
            Write-InternalErrorLog -ErrorRecord $_ -Operation "item_index"
        }
        $script:ItemDetails = $details
    }
    return $script:ItemDetails["$Game|$ItemId"]
}

function ConvertTo-StandardRecord {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game,
        [string]$FallbackGachaType = "unknown"
    )

    # This runs once for every stored record on each archive load, so read the
    # fields in one pass. PowerShell hashtable keys are case-insensitive.
    $fields = @{}
    if ($Record -is [System.Collections.IDictionary]) {
        foreach ($key in $Record.Keys) { $fields[[string]$key] = $Record[$key] }
    } else {
        foreach ($property in $Record.PSObject.Properties) { $fields[$property.Name] = $property.Value }
    }

    $id = [string]$fields["id"]
    if ([string]::IsNullOrWhiteSpace($id)) {
        Throw-PublicError -Status 400 -Code "invalid_uigf_record" -Message "匯入資料含有缺少 id 的抽卡紀錄。"
    }

    $time = [string]$fields["time"]
    if ([string]::IsNullOrWhiteSpace($time)) {
        Throw-PublicError -Status 400 -Code "invalid_uigf_record" -Message "匯入資料含有缺少 time 的抽卡紀錄。"
    }

    $gachaType = [string]$fields["gacha_type"]
    $uigfGachaType = [string]$fields["uigf_gacha_type"]
    if ([string]::IsNullOrWhiteSpace($gachaType)) {
        $gachaType = if (-not [string]::IsNullOrWhiteSpace($uigfGachaType)) { $uigfGachaType } else { $FallbackGachaType }
    }
    if ([string]::IsNullOrWhiteSpace($uigfGachaType)) {
        $uigfGachaType = $gachaType
    }
    if ($Game -eq "nap") {
        $gachaType = ConvertTo-NapPoolType -Type $gachaType
    }

    $itemId = [string]$fields["item_id"]
    $name = [string]$fields["name"]
    if ([string]::IsNullOrWhiteSpace($name)) { $name = ([string]$fields["item_name"]).Trim() }
    $itemType = [string]$fields["item_type"]
    $rankType = [string]$fields["rank_type"]
    # Versions up to 1.1.1 stored made-up values for a record that came without
    # them. Unknown fields now stay empty, so better data can still fill them.
    if ($name -eq "未知項目") {
        $name = ""
        $itemType = ""
        $rankType = ""
    }
    if (($name -eq "") -or ($itemType -eq "") -or ($rankType -eq "")) {
        $details = Get-ItemDetails -Game $Game -ItemId $itemId
        if ($null -ne $details) {
            if ($name -eq "") { $name = $details.Name }
            if ($itemType -eq "") { $itemType = $details.Type }
            if ($rankType -eq "") { $rankType = $details.Rank }
        }
    }
    $count = [string]$fields["count"]

    $normalized = [ordered]@{
        id = $id
        item_id = $itemId
        name = $name
        item_type = $itemType
        rank_type = $rankType
        count = if ($count -eq "") { "1" } else { $count }
        time = $time
        gacha_type = $gachaType
    }

    if ($Game -eq "hk4e") {
        $normalized["uigf_gacha_type"] = $uigfGachaType
        # Lightrace Wish shares gacha_type 500 (and its pity) with Chronicled
        # Wish; op_gacha_type 5001 is the only field that tells them apart.
        if (([string]$fields["op_gacha_type"]) -eq "5001") {
            $normalized["op_gacha_type"] = "5001"
        }
    }

    $gachaId = [string]$fields["gacha_id"]
    if (-not [string]::IsNullOrWhiteSpace($gachaId)) {
        $normalized["gacha_id"] = $gachaId
    }

    if ($null -ne $fields["is_up"]) {
        $normalized["is_up"] = $fields["is_up"]
    }

    return [pscustomobject]$normalized
}

function Sort-RecordList {
    param([object[]]$Records)

    if (($null -eq $Records) -or ($Records.Count -eq 0)) {
        return @()
    }
    # A ten-pull shares one timestamp, so the numeric record id decides the order
    # inside it. Padding keeps ids of different lengths in numeric order.
    $keys = New-Object string[] $Records.Count
    for ($index = 0; $index -lt $Records.Count; $index++) {
        $record = $Records[$index]
        $keys[$index] = ([string]$record.time) + "|" + ([string]$record.id).PadLeft(24, '0')
    }
    $sorted = [object[]]$Records.Clone()
    # The casts matter: without them PowerShell picks the generic overload, which
    # sorts a converted copy and leaves $sorted in its old order without an error.
    [Array]::Sort([Array]$keys, [Array]$sorted, [Collections.IComparer][StringComparer]::Ordinal)
    return $sorted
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
    $timestamp = [string](Get-ObjectValue -Object $info -Name "export_timestamp" -Default "")
    if ($timestamp -match '^[0-9]{1,12}$') { $result.info.export_timestamp = $timestamp }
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
            $positions = @{}
            $rawList = Get-ObjectValue -Object $rawAccount -Name "list" -Default @()
            foreach ($rawRecord in @($rawList)) {
                if ($null -eq $rawRecord) {
                    continue
                }
                $record = ConvertTo-StandardRecord -Record $rawRecord -Game $game
                $recordId = [string]$record.id
                if ($positions.ContainsKey($recordId)) {
                    $records[[int]$positions[$recordId]] = $record
                } else {
                    $positions[$recordId] = $records.Add($record)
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

                $records = $recordMaps[$game][$uid]
                foreach ($record in @($account.list)) {
                    $recordId = [string]$record.id
                    $stored = $records[$recordId]
                    if (($null -ne $stored) -and (-not [object]::ReferenceEquals($stored, $record))) {
                        # An imported file may hold nothing but ids for a pull that
                        # is stored in full. Never trade a known value for a blank.
                        foreach ($name in @("item_id", "name", "item_type", "rank_type", "op_gacha_type", "gacha_id", "is_up")) {
                            $known = $stored.PSObject.Properties[$name]
                            if (($null -eq $known) -or ([string]$known.Value -eq "")) { continue }
                            $given = $record.PSObject.Properties[$name]
                            if ($null -eq $given) {
                                $record.PSObject.Properties.Add((New-Object Management.Automation.PSNoteProperty -ArgumentList $name, $known.Value))
                            } elseif ([string]$given.Value -eq "") {
                                $given.Value = $known.Value
                            }
                        }
                    }
                    $records[$recordId] = $record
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

function Get-ArchiveFileStamp {
    if (-not (Test-Path -LiteralPath $script:ArchivePath -PathType Leaf)) { return "" }
    $file = Get-Item -LiteralPath $script:ArchivePath
    return "{0}|{1}" -f $file.LastWriteTimeUtc.Ticks, $file.Length
}

function Set-ArchiveCache {
    param(
        [Parameter(Mandatory = $true)]$Archive,
        [string]$Json = ""
    )

    # Only this service writes archive.json, and it answers one request at a
    # time. The stamp still catches a file that was replaced by hand.
    $script:ArchiveCache = [pscustomobject]@{
        Stamp = Get-ArchiveFileStamp
        Archive = $Archive
        Json = $Json
    }
}

function Get-ArchiveJson {
    $archive = Read-Archive
    if ([string]::IsNullOrEmpty([string]$script:ArchiveCache.Json)) {
        $script:ArchiveCache.Json = $archive | ConvertTo-Json -Compress -Depth 32
    }
    return [string]$script:ArchiveCache.Json
}

function Get-Sha256 {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)

    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        return [BitConverter]::ToString($algorithm.ComputeHash($Bytes)).Replace("-", "")
    } finally {
        $algorithm.Dispose()
    }
}

function Get-ArchiveSeal {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)

    # A newer item index can name items that were unknown at the last check.
    return "$($script:ServiceVersion) $((Get-ItemIndex).Version) $(Get-Sha256 -Bytes $Bytes)"
}

function Save-ArchiveSeal {
    param([Parameter(Mandatory = $true)][string]$Json)

    # Without a seal the next start checks everything, so records that still wait
    # for an item id get another chance.
    try {
        if ($Json.Contains('"item_id":""')) {
            [IO.File]::Delete($script:ArchiveSealPath)
        } else {
            [IO.File]::WriteAllText($script:ArchiveSealPath, (Get-ArchiveSeal -Bytes $script:Utf8NoBom.GetBytes($Json)))
        }
    } catch {
        Write-RunLog -Level Warning -Event "archive.seal.failed" -Code $_.Exception.GetType().Name -Message $_.Exception.Message
    }
}

function Test-ArchiveSeal {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)

    # Checking every record again is most of the start-up time. A file that is
    # byte for byte what this version saved last, with the same item index, does
    # not need it.
    try {
        return ([IO.File]::ReadAllText($script:ArchiveSealPath) -ceq (Get-ArchiveSeal -Bytes $Bytes))
    } catch {
        return $false
    }
}

function Move-ArchiveIntoPlace {
    param([Parameter(Mandatory = $true)][string]$Path)

    # At any moment archive.json or archive.previous.json is complete, and
    # Read-Archive uses the second when a crash leaves the first one missing.
    $problem = $null
    for ($attempt = 1; $attempt -le 10; $attempt++) {
        try {
            if (-not (Test-Path -LiteralPath $script:ArchivePath -PathType Leaf)) {
                Move-Item -LiteralPath $Path -Destination $script:ArchivePath
                return
            }
            try {
                [IO.File]::Replace($Path, $script:ArchivePath, $script:PreviousArchivePath, $true)
            } catch {
                # A read-only file, or a drive that cannot replace in one step.
                Copy-Item -LiteralPath $script:ArchivePath -Destination $script:PreviousArchivePath -Force
                Move-Item -LiteralPath $Path -Destination $script:ArchivePath -Force
            }
            return
        } catch {
            # A virus scanner or a cloud client may hold the file for a moment.
            $problem = $_
            Start-Sleep -Milliseconds 200
        }
    }
    Write-InternalErrorLog -ErrorRecord $problem -Operation "archive.write"
    Throw-PublicError -Status 500 -Code "archive_unwritable" -Message "無法寫入 local\data\archive.json，檔案可能正被其他程式使用。這次的變更沒有存檔，原有記錄沒有受影響；請稍候再試一次。"
}

function Save-Archive {
    param(
        [Parameter(Mandatory = $true)]$Archive,
        [switch]$KeepTime
    )

    # The page shows this time as the last update of the records.
    if (-not $KeepTime) { $Archive.info.export_timestamp = [string](Get-UnixTimestamp) }
    $Archive.info.export_app = $script:ServiceName
    $Archive.info.export_app_version = $script:ServiceVersion
    $Archive.info.version = $script:UigfVersion

    if (-not (Test-Path -LiteralPath $script:DataRoot -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $script:DataRoot -Force)
    }

    # Compact JSON is a quarter of the size and loads twice as fast. The export
    # keeps line breaks for people who open it.
    $json = $Archive | ConvertTo-Json -Compress -Depth 32
    $bytes = $script:Utf8NoBom.GetBytes($json)
    if ($bytes.Length -gt $script:MaxArchiveBytes) {
        Throw-PublicError -Status 413 -Code "archive_too_large" -Message "本機檔案已超過安全大小上限，請先匯出備份並整理資料。"
    }

    $temporaryPath = Join-Path $script:DataRoot ("archive.{0}.tmp" -f [Guid]::NewGuid().ToString("N"))
    try {
        $stream = [IO.File]::Create($temporaryPath)
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            # Without this, a power cut can leave an empty file under the new name.
            $stream.Flush($true)
        } finally {
            $stream.Dispose()
        }
        Move-ArchiveIntoPlace -Path $temporaryPath
    } finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force
        }
    }

    Save-ArchiveSeal -Json $json

    # Do not publish new statistics until the atomic archive write succeeded.
    [void](Update-ArchiveStatisticsCache -Archive $Archive)
    Set-ArchiveCache -Archive $Archive -Json $json
}

function New-ArchiveBackup {
    param(
        [Parameter(Mandatory = $true)][ValidatePattern('^[a-z0-9][a-z0-9.-]{0,63}$')][string]$Reason,
        [switch]$Move
    )

    if (-not (Test-Path -LiteralPath $script:ArchivePath -PathType Leaf)) { return "" }

    $backupRoot = [IO.Path]::GetFullPath((Join-Path $script:DataRoot "backups"))
    $dataBoundary = $script:DataRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $backupRoot.StartsWith($dataBoundary, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Unsafe archive backup path."
    }
    if (-not (Test-Path -LiteralPath $backupRoot -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $backupRoot -Force)
    }

    $fileName = "archive.{0}-{1}-{2}.json" -f $Reason, [DateTime]::UtcNow.ToString("yyyyMMdd-HHmmss"), [Guid]::NewGuid().ToString("N").Substring(0, 8)
    $backupPath = [IO.Path]::GetFullPath((Join-Path $backupRoot $fileName))
    $backupBoundary = $backupRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $backupPath.StartsWith($backupBoundary, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Unsafe archive backup file path."
    }
    if ($Move) {
        Move-Item -LiteralPath $script:ArchivePath -Destination $backupPath
    } else {
        Copy-Item -LiteralPath $script:ArchivePath -Destination $backupPath
    }
    return $backupPath
}

function ConvertFrom-ArchiveBytes {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$Bytes)

    # A StreamReader also skips the byte order mark some editors add.
    $reader = New-Object IO.StreamReader -ArgumentList (New-Object IO.MemoryStream -ArgumentList (, $Bytes)), ([Text.Encoding]::UTF8)
    $text = $reader.ReadToEnd()
    $document = $null
    try {
        $document = $text | ConvertFrom-Json
    } catch {
        # Any other error, such as too little memory, says nothing about the file.
        if ($_.Exception -isnot [ArgumentException]) { throw }
    }
    if ($document -isnot [Management.Automation.PSCustomObject]) {
        Throw-PublicError -Status 500 -Code "invalid_uigf" -Message "檔案內容不是有效的 JSON。"
    }
    return [pscustomobject]@{ Text = $text; Document = $document }
}

function Test-ArchiveDamage {
    param([Parameter(Mandatory = $true)]$ErrorRecord, $Document)

    # Only content that cannot be an archive counts. A locked file, a file from a
    # newer version or a mistake in this program must never set data aside.
    $code = (Get-PublicErrorInfo -ErrorRecord $ErrorRecord).Code
    if ($code -eq "unsupported_uigf") {
        $version = [string](Get-ObjectValue -Object (Get-ObjectValue -Object $Document -Name "info") -Name "version" -Default "")
        return ($version -notmatch '^v(?:[5-9]|[1-9][0-9]+)\.')
    }
    return ($code -in @("invalid_uigf", "invalid_uigf_account", "invalid_uigf_record"))
}

function Restore-ArchiveCopy {
    # Refusing to start would lock the player out of everything that is still
    # fine, so the newest readable copy takes over. A damaged file is kept, and
    # moved away first: saving would make it the previous version otherwise.
    $damagedPath = New-ArchiveBackup -Reason "damaged" -Move
    $copies = @(
        Get-ChildItem -LiteralPath $script:DataRoot -Filter "archive.previous.json" -File
        Get-ChildItem -LiteralPath (Join-Path $script:DataRoot "backups") -Filter "archive.before-*.json" -File -ErrorAction SilentlyContinue
    )
    $archive = $null
    $source = ""
    # Backups keep the time of the file they were copied from.
    foreach ($copy in @($copies | Sort-Object LastWriteTimeUtc -Descending)) {
        try {
            $candidate = ConvertTo-NormalizedArchive -Document (ConvertFrom-ArchiveBytes -Bytes ([IO.File]::ReadAllBytes($copy.FullName))).Document
        } catch {
            continue
        }
        if ((Get-ArchiveStatistics -Archive $candidate).records -eq 0) { continue }
        $archive = (Repair-GenshinItemIds -Archive $candidate).Archive
        $source = $copy.Name
        break
    }
    if ($null -eq $archive) { $archive = New-EmptyArchive }
    Save-Archive -Archive $archive -KeepTime
    if (($damagedPath -eq "") -and ($source -eq "")) { return $archive }
    $script:ArchiveRecovery = [pscustomobject][ordered]@{
        records = (Get-ArchiveStatistics -Archive $archive).records
        savedAt = [string]$archive.info.export_timestamp
        damagedFile = if ($damagedPath -eq "") { "" } else { "local\data\backups\$(Split-Path -Leaf $damagedPath)" }
    }
    Write-RunLog -Level Warning -Event "archive.recovered" -Code $(if ($damagedPath -eq "") { "archive_missing" } else { "archive_damaged" }) -Details ([ordered]@{
        restoredFrom = $source
        records = $script:ArchiveRecovery.records
    })
    return $archive
}

function Read-Archive {
    if (-not (Test-Path -LiteralPath $script:ArchivePath -PathType Leaf)) {
        if (Test-Path -LiteralPath $script:PreviousArchivePath -PathType Leaf) { return Restore-ArchiveCopy }
        $empty = New-EmptyArchive
        Save-Archive -Archive $empty
        return $empty
    }

    if (($null -ne $script:ArchiveCache) -and ($script:ArchiveCache.Stamp -eq (Get-ArchiveFileStamp))) {
        return $script:ArchiveCache.Archive
    }

    $file = Get-Item -LiteralPath $script:ArchivePath
    if ($file.Length -gt $script:MaxArchiveBytes) {
        Throw-PublicError -Status 413 -Code "archive_too_large" -Message "本機檔案已超過安全大小上限，請還原較小的備份。"
    }

    try {
        $bytes = [IO.File]::ReadAllBytes($script:ArchivePath)
    } catch {
        Write-InternalErrorLog -ErrorRecord $_ -Operation "archive.read"
        Throw-PublicError -Status 500 -Code "archive_unreadable" -Message "無法讀取 local\data\archive.json，檔案可能正被其他程式使用。請稍候再試；檔案沒有被更動。"
    }
    $document = $null
    try {
        $content = ConvertFrom-ArchiveBytes -Bytes $bytes
        $text = $content.Text
        $document = $content.Document
        if (Test-ArchiveSeal -Bytes $bytes) {
            [void](Update-ArchiveStatisticsCache -Archive $document)
            Set-ArchiveCache -Archive $document -Json $text
            return $document
        }
        $archive = ConvertTo-NormalizedArchive -Document $document
    } catch {
        if (-not (Test-ArchiveDamage -ErrorRecord $_ -Document $document)) { throw }
        return Restore-ArchiveCopy
    }

    # Keep one untouched copy the first time a different version opens this file.
    $writtenBy = [string](Get-ObjectValue -Object (Get-ObjectValue -Object $document -Name "info") -Name "export_app_version" -Default "")
    $statistics = Get-ArchiveStatistics -Archive $archive
    $isUpgrade = ($writtenBy -ne $script:ServiceVersion) -and ([int]$statistics.records -gt 0)

    $repair = Repair-GenshinItemIds -Archive $archive
    if ($isUpgrade -or ([int]$repair.Repaired -gt 0)) {
        $reason = if ($isUpgrade) { "v$($script:ServiceVersion)" } else { "item-id-repair" }
        [void](New-ArchiveBackup -Reason "before-$reason")
        Save-Archive -Archive $repair.Archive -KeepTime
        Write-RunLog -Level Info -Event "archive.migrated" -Details ([ordered]@{
            reason = $reason
            records = [int]$statistics.records
            repaired = [int]$repair.Repaired
            unresolved = [int]$repair.Unresolved
        })
    } else {
        [void](Update-ArchiveStatisticsCache -Archive $repair.Archive)
        $json = $repair.Archive | ConvertTo-Json -Compress -Depth 32
        if ($json -ceq $text) { Save-ArchiveSeal -Json $json }
        Set-ArchiveCache -Archive $repair.Archive -Json $json
    }
    if (([int]$repair.Unresolved -gt 0) -and (-not $script:RepairWarningLogged)) {
        $script:RepairWarningLogged = $true
        Write-RunLog -Level Warning -Event "archive.item_ids.incomplete" -Code "incomplete_item_metadata" -Details ([ordered]@{
            unresolved = [int]$repair.Unresolved
        })
    }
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
        409 { return "Conflict" }
        413 { return "Payload Too Large" }
        415 { return "Unsupported Media Type" }
        429 { return "Too Many Requests" }
        499 { return "Client Closed Request" }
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
    # A negative length marks a stream: its body ends when the connection closes.
    if ($ContentLength -ge 0) { [void]$builder.Append("Content-Length: $ContentLength`r`n") }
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

function Register-RequestFailure {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)]$Info
    )

    $diagnosticId = [string](Get-ObjectValue -Object $Context -Name "DiagnosticId" -Default "")
    $requestUrl = Get-ObjectValue -Object $Context.Request -Name "Url" -Default $null
    $requestPath = if ($null -ne $requestUrl) { [string]$requestUrl.AbsolutePath } else { "unknown" }
    if ([string]$Info.Code -ne "sync_cancelled") {
        $script:LastErrorCode = [string]$Info.Code
        $script:LastDiagnosticId = $diagnosticId
    }
    Write-RunLog -Level Warning -Event "http.api.failed" -DiagnosticId $diagnosticId -Code ([string]$Info.Code) -Message ([string]$Info.Message) -Details ([ordered]@{
        method = [string]$Context.Request.HttpMethod
        route = $requestPath
        status = [int]$Info.Status
    })
    return [pscustomobject][ordered]@{
        ok = $false
        diagnosticId = $diagnosticId
        error = [pscustomobject][ordered]@{
            code = [string]$Info.Code
            message = [string]$Info.Message
        }
    }
}

function Write-ErrorResponse {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)]$Info
    )

    $payload = Register-RequestFailure -Context $Context -Info $Info
    try {
        Write-JsonResponse -Context $Context -Value $payload -Status ([int]$Info.Status)
    } catch {
        Close-HttpContext -Context $Context
    }
}

function Write-SyncStreamEvent {
    param([Parameter(Mandatory = $true)]$Value)

    $context = $script:SyncClient.Context
    $bytes = $script:Utf8NoBom.GetBytes(($Value | ConvertTo-Json -Compress -Depth 16) + "`n")
    try {
        $context.Stream.Write($bytes, 0, $bytes.Length)
        $context.Stream.Flush()
    } catch {
        Throw-PublicError -Status 499 -Code "sync_cancelled" -Message "同步已取消，本次沒有寫入任何記錄。"
    }
}

function Send-SyncProgress {
    param([Parameter(Mandatory = $true)][System.Collections.IDictionary]$Details)

    if (($null -eq $script:SyncClient) -or (-not $script:SyncClient.Streaming)) { return }
    $entry = [ordered]@{ type = "progress" }
    foreach ($key in $Details.Keys) { $entry[[string]$key] = $Details[$key] }
    Write-SyncStreamEvent -Value ([pscustomobject]$entry)
}

function Assert-SyncClientConnected {
    # The page drops its connection when the player cancels, reloads, or closes
    # the window. A readable socket without data means exactly that.
    if ($null -eq $script:SyncClient) { return }
    $closed = $false
    try {
        $socket = $script:SyncClient.Context.Client.Client
        $closed = $socket.Poll(0, [Net.Sockets.SelectMode]::SelectRead) -and ($socket.Available -eq 0)
    } catch {
        $closed = $true
    }
    if ($closed) {
        Throw-PublicError -Status 499 -Code "sync_cancelled" -Message "同步已取消，本次沒有寫入任何記錄。"
    }
}

function Wait-SyncDelay {
    param([Parameter(Mandatory = $true)][int]$Milliseconds)

    $remaining = $Milliseconds
    while ($remaining -gt 0) {
        Assert-SyncClientConnected
        $slice = [Math]::Min(250, $remaining)
        Start-Sleep -Milliseconds $slice
        $remaining -= $slice
    }
}

function Invoke-SyncRequest {
    param([Parameter(Mandatory = $true)]$Context)

    $body = Read-RequestJson -Request $Context.Request -MaximumBytes $script:MaxSyncBodyBytes
    $base = Read-Archive
    # A first sync can take minutes, so the page asks for one JSON line per step.
    # Other callers still get a single JSON document.
    $streaming = ([string]$Context.Request.Headers["Accept"]) -match '(?i)application/x-ndjson'
    $script:SyncClient = [pscustomobject]@{ Context = $Context; Streaming = $streaming }
    try {
        if ($streaming) {
            Write-HttpResponseHead -Context $Context -Status 200 -ContentType "application/x-ndjson; charset=utf-8" -ContentLength -1 -ExtraHeaders ([ordered]@{ "Cache-Control" = "no-store" })
            $Context.Stream.Flush()
        }
        $sync = Invoke-ArchiveSync -Body $body -BaseArchive $base -DiagnosticId ([string]$Context.DiagnosticId)
        # Saved even without new records: the archive is now known to be up to date.
        Save-Archive -Archive $sync.Archive
        $added = 0
        foreach ($item in @($sync.Results)) { $added += [int]$item.added }
        $payload = [ordered]@{
            ok = $true
            diagnosticId = [string]$sync.DiagnosticId
            added = $added
            results = @($sync.Results)
            archive = Get-ArchiveStatistics -Archive $sync.Archive
        }
        if (-not $streaming) {
            Write-JsonResponse -Context $Context -Value ([pscustomobject]$payload)
            return
        }
        $payload.Insert(0, "type", "result")
        try {
            Write-SyncStreamEvent -Value ([pscustomobject]$payload)
        } catch {
            # The records are already saved; the page reads them on its next load.
        }
        Write-RunLog -Level Info -Event "http.api.completed" -DiagnosticId ([string]$Context.DiagnosticId) -Details ([ordered]@{
            method = "POST"
            route = "/api/sync"
            status = 200
        })
        Close-HttpContext -Context $Context
    } catch {
        if (-not $streaming) { throw }
        # The 200 header is already sent, so the failure is the last line.
        Write-InternalErrorLog -ErrorRecord $_ -Operation "sync" -DiagnosticId ([string]$Context.DiagnosticId)
        $failure = Register-RequestFailure -Context $Context -Info (Get-PublicErrorInfo -ErrorRecord $_)
        try {
            Write-SyncStreamEvent -Value ([pscustomobject][ordered]@{
                type = "error"
                ok = $false
                diagnosticId = $failure.diagnosticId
                error = $failure.error
            })
        } catch {
            # Nobody is listening any more.
        }
        Close-HttpContext -Context $Context
    } finally {
        $script:SyncClient = $null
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
        ".avif" { return "image/avif" }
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
        # The page only ever needs its own files and this service. No other site
        # may show it in a frame and trick the user into pressing its buttons.
        $headers["Content-Security-Policy"] = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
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

function Write-ItemImage {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)][string]$Key
    )

    # The page asks for dozens of these at a time, so unlike the API they leave no
    # trace in the log, not even when an item has no picture.
    $entry = (Get-ItemImages)[$Key]
    $content = New-Object IO.MemoryStream
    if ($null -ne $entry) {
        $stream = $entry.Open()
        try { $stream.CopyTo($content) } finally { $stream.Dispose() }
    }
    try {
        if ($null -eq $entry) {
            Write-HttpResponseHead -Context $Context -Status 404 -ContentType "text/plain" -ContentLength 0
        } else {
            # The address holds the version of the index, so what it leads to never changes.
            Write-HttpResponseHead -Context $Context -Status 200 -ContentType (Get-MimeType -Path $entry.FullName) -ContentLength $content.Length -ExtraHeaders @{
                "Cache-Control" = "private, max-age=31536000, immutable"
            }
            if ($Context.Request.HttpMethod -ne "HEAD") { $content.WriteTo($Context.Stream) }
        }
        $Context.Stream.Flush()
    } finally {
        Close-HttpContext -Context $Context
    }
}

function Get-ExportDocument {
    param([Parameter(Mandatory = $true)]$Archive)

    # UIGF lets these fields be absent, but not empty.
    $optional = @("name", "item_type", "rank_type")
    $export = New-EmptyArchive
    foreach ($game in @("hk4e", "hkrpg", "nap")) {
        $export.$game = @(foreach ($account in @($Archive.$game)) {
            $records = @(foreach ($record in @($account.list)) {
                if (($record.name -ne "") -and ($record.item_type -ne "") -and ($record.rank_type -ne "")) { $record; continue }
                $known = [ordered]@{}
                foreach ($property in $record.PSObject.Properties) {
                    if (($property.Name -in $optional) -and ($property.Value -eq "")) { continue }
                    $known[$property.Name] = $property.Value
                }
                [pscustomobject]$known
            })
            [pscustomobject][ordered]@{ uid = $account.uid; timezone = $account.timezone; lang = $account.lang; list = $records }
        })
    }
    return $export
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
            $prefix = (ConvertTo-CsvField $game) + "," + (ConvertTo-CsvField ([string]$account.uid) -ExcelNumericText)
            foreach ($record in @($account.list)) {
                $uigfPool = $record.PSObject.Properties["uigf_gacha_type"]
                $values = @(
                    $prefix,
                    (ConvertTo-CsvField $record.time),
                    (ConvertTo-CsvField $record.gacha_type),
                    (ConvertTo-CsvField $(if ($null -ne $uigfPool) { $uigfPool.Value } else { $record.gacha_type })),
                    (ConvertTo-CsvField $record.rank_type),
                    (ConvertTo-CsvField $record.name),
                    (ConvertTo-CsvField $record.item_type),
                    (ConvertTo-CsvField $record.item_id -ExcelNumericText),
                    (ConvertTo-CsvField $record.count),
                    (ConvertTo-CsvField $record.id -ExcelNumericText)
                )
                [void]$builder.AppendLine(($values -join ','))
            }
        }
    }
    return ,$script:Utf8WithBom.GetBytes($builder.ToString())
}

function Import-ArchiveDocument {
    param(
        [Parameter(Mandatory = $true)]$Document,
        [string]$DiagnosticId = "",
        [string]$Source = "file"
    )

    # Genshin items the index does not know yet are kept without an id and
    # repaired later; one of them must not block a whole backup.
    $repair = Repair-GenshinItemIds -Archive (ConvertTo-NormalizedArchive -Document $Document)
    $base = Read-Archive
    $merge = Merge-UigfArchives -Base $base -Incoming $repair.Archive
    # The page cannot undo an import, for example of somebody else's file.
    if ((Get-ArchiveStatistics -Archive $base).records -gt 0) {
        $backup = New-ArchiveBackup -Reason "before-import"
        Get-ChildItem -LiteralPath (Split-Path -Parent $backup) -Filter "archive.before-import-*.json" -File |
            Sort-Object Name -Descending | Select-Object -Skip 10 | Remove-Item -Force
    }
    Save-Archive -Archive $merge.Archive
    Write-RunLog -Level Info -Event "archive.import.completed" -DiagnosticId $DiagnosticId -Details ([ordered]@{
        source = $Source
        added = [int]$merge.Added
        total = [int]$merge.Total
        unresolved = [int]$repair.Unresolved
    })
    return [ordered]@{
        ok = $true
        added = [int]$merge.Added
        addedByGame = $merge.AddedByGame
        total = [int]$merge.Total
        unresolved = [int]$repair.Unresolved
        archive = Get-ArchiveStatistics -Archive $merge.Archive
    }
}

function Find-PreviousArchives {
    # Up to v1.3.1 every release was unpacked into a folder of its own and started
    # empty. Such folders usually lie side by side, so look there and one level up.
    $appRoot = Split-Path -Parent $script:ScriptRoot
    $appNames = @(@((Split-Path -Leaf $appRoot), "星塵檔案") | Select-Object -Unique)
    $found = New-Object System.Collections.ArrayList
    $level = Split-Path -Parent $appRoot
    for ($depth = 0; ($depth -lt 2) -and (-not [string]::IsNullOrEmpty($level)); $depth++) {
        foreach ($folder in @(Get-ChildItem -LiteralPath $level -Directory -ErrorAction SilentlyContinue | Select-Object -First 500)) {
            foreach ($relative in @("local\data\archive.json") + @($appNames | ForEach-Object { "$_\local\data\archive.json" })) {
                $path = Join-Path $folder.FullName $relative
                if ([string]::Equals($path, $script:ArchivePath, [StringComparison]::OrdinalIgnoreCase)) { continue }
                if (Test-Path -LiteralPath $path -PathType Leaf) { [void]$found.Add((Get-Item -LiteralPath $path)) }
            }
        }
        $level = Split-Path -Parent $level
    }
    return @($found.ToArray() | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 40)
}

function Import-PreviousArchives {
    param([string]$DiagnosticId = "")

    # Older folders are only read. Records this archive already has stay as they
    # are; of the rest, the copy from the most recently used folder is taken.
    $current = Read-Archive
    $known = Get-ArchiveRecordKeys -Archive $current
    $owners = @{}
    foreach ($game in @("hk4e", "hkrpg", "nap")) {
        foreach ($account in @($current.$game)) { $owners["$game|$([string]$account.uid)"] = $account }
    }
    $accounts = @{ hk4e = @{}; hkrpg = @{}; nap = @{} }
    $folders = 0
    $contributing = 0
    $added = 0
    foreach ($file in @(Find-PreviousArchives)) {
        try {
            if ($file.Length -gt $script:MaxArchiveBytes) { throw "The archive is too large." }
            $document = [IO.File]::ReadAllText($file.FullName, $script:Utf8NoBom) | ConvertFrom-Json
        } catch {
            Write-InternalErrorLog -ErrorRecord $_ -Operation "archive.previous.read" -DiagnosticId $DiagnosticId
            continue
        }
        $folders++
        $before = $added
        foreach ($game in @("hk4e", "hkrpg", "nap")) {
            foreach ($account in @(Get-ObjectValue -Object $document -Name $game -Default @())) {
                if ($null -eq $account) { continue }
                $uid = [string]$account.uid
                foreach ($record in @($account.list)) {
                    if ($null -eq $record) { continue }
                    $key = "$game|$uid|$([string]$record.id)"
                    if ($known.ContainsKey($key)) { continue }
                    $known[$key] = $true
                    if (-not $accounts[$game].ContainsKey($uid)) {
                        # An account this archive knows keeps its time zone and language.
                        $owner = if ($owners.ContainsKey("$game|$uid")) { $owners["$game|$uid"] } else { $account }
                        $accounts[$game][$uid] = [pscustomobject]@{ uid = $uid; timezone = $owner.timezone; lang = $owner.lang; list = (New-Object System.Collections.ArrayList) }
                    }
                    [void]$accounts[$game][$uid].list.Add($record)
                    $added++
                }
            }
        }
        if ($added -gt $before) { $contributing++ }
    }
    if ($folders -eq 0) {
        Throw-PublicError -Status 404 -Code "previous_archive_not_found" -Message "在這個資料夾附近找不到舊版的記錄。請改用「匯入 UIGF」，選擇舊版資料夾裡的 local\data\archive.json。"
    }
    if ($added -eq 0) {
        return [ordered]@{ ok = $true; added = 0; folders = $folders }
    }

    $incoming = New-EmptyArchive
    foreach ($game in @("hk4e", "hkrpg", "nap")) { $incoming.$game = @($accounts[$game].Values) }
    $result = Import-ArchiveDocument -Document $incoming -DiagnosticId $DiagnosticId -Source "previous"
    $result["folders"] = $contributing
    return $result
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
            # The history page sends both codes: gacha_type is an alias and
            # real_gacha_type is the code stored in every record.
            return @(
                [pscustomobject]@{ Type = "1"; Alias = "1001"; Optional = $false },
                [pscustomobject]@{ Type = "2"; Alias = "2001"; Optional = $false },
                [pscustomobject]@{ Type = "3"; Alias = "3001"; Optional = $false },
                [pscustomobject]@{ Type = "5"; Alias = "5001"; Optional = $true },
                [pscustomobject]@{ Type = "102"; Alias = "12001"; Optional = $true },
                [pscustomobject]@{ Type = "103"; Alias = "13001"; Optional = $true }
            )
        }
    }
}

function New-PrivateHttpClient {
    param(
        [switch]$Release,
        [int]$TimeoutSeconds = 0
    )

    # A gacha link is a secret, so it goes straight to the official server and
    # nowhere else. Downloading a release sends nothing about the player: that
    # may use the system proxy and follow GitHub to its file server.
    [void][Reflection.Assembly]::LoadWithPartialName("System.Net.Http")
    $handler = New-Object Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = [bool]$Release
    $handler.UseProxy = [bool]$Release
    $handler.UseCookies = $false
    $handler.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
    $client = New-Object Net.Http.HttpClient -ArgumentList $handler, $true
    # The official page itself waits 40 seconds: banner launches are that slow.
    $client.Timeout = [TimeSpan]::FromSeconds($(if ($TimeoutSeconds -gt 0) { $TimeoutSeconds } elseif ($Release) { 20 } else { 45 }))
    $client.MaxResponseContentBufferSize = $(if ($Release) { 32MB } else { 4MB })
    $client.DefaultRequestHeaders.UserAgent.ParseAdd("StarDustArchive/$($script:ServiceVersion)")
    return $client
}

function New-GachaPageUri {
    param(
        [Parameter(Mandatory = $true)]$Captured,
        [Parameter(Mandatory = $true)][string]$PoolType,
        [Parameter(Mandatory = $true)][string]$EndId,
        [string]$PoolAlias = "",
        [switch]$Fallback
    )

    $query = @{}
    foreach ($key in $Captured.Query.Keys) {
        $query[[string]$key] = [string]$Captured.Query[$key]
    }
    # A link taken from the cache may be any request the page made. begin_id
    # belongs to its "previous page" button and would turn paging around.
    foreach ($name in @("begin_id", "real_gacha_type")) { [void]$query.Remove($name) }
    if ($Captured.Game -eq "hk4e") {
        # Genshin omits item_id. Request one of the four languages included in
        # the bundled offline index so every new response can be made UIGF-valid.
        $query["lang"] = if ($Captured.Uri.DnsSafeHost.EndsWith(".mihoyo.com", [StringComparison]::OrdinalIgnoreCase)) { "zh-cn" } else { "zh-tw" }
    }
    if ($Captured.Game -eq "hkrpg") {
        # 3.5.0 and later answer in list_v2, grouped for display. 3.4.0 keeps the
        # flat list with one row per warp.
        $query["version_switch"] = "3.4.0"
    }
    # The official API uses end_id as its cursor.  Keep page at 1 so the cursor
    # cannot skip a page when the upstream list changes during a long sync.
    $query["page"] = "1"
    $query["size"] = "20"
    $query["end_id"] = $EndId
    $query["gacha_type"] = $PoolType
    if ($Captured.Game -eq "nap") {
        $query["real_gacha_type"] = $PoolType
        if ($Fallback -or [string]::IsNullOrWhiteSpace($PoolAlias)) {
            [void]$query.Remove("gacha_type")
        } else {
            $query["gacha_type"] = $PoolAlias
        }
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

function Wait-HttpTask {
    param(
        [Parameter(Mandatory = $true)]$Task,
        [int]$TimeoutSeconds = 0
    )

    # Waiting in short steps lets a cancelled sync stop during a slow request.
    $deadline = [DateTime]::UtcNow.AddSeconds($(if ($TimeoutSeconds -gt 0) { $TimeoutSeconds } else { 3600 }))
    while (-not $Task.IsCompleted) {
        [void][Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]@($Task), 250)
        if ($Task.IsCompleted) { break }
        Assert-SyncClientConnected
        if ([DateTime]::UtcNow -gt $deadline) { throw (New-Object TimeoutException) }
    }
    return $Task.GetAwaiter().GetResult()
}

function Invoke-GachaPage {
    param(
        [Parameter(Mandatory = $true)][Net.Http.HttpClient]$Client,
        [Parameter(Mandatory = $true)][Uri]$Uri,
        [switch]$OptionalPool,
        [switch]$Once
    )

    $maximumFailures = if ($Once) { 1 } else { 4 }
    $maximumWaits = if ($Once) { 0 } else { 5 }
    $failures = 0
    $waits = 0
    while ($true) {
        $responseText = ""
        $response = $null
        try {
            $response = Wait-HttpTask -Task $Client.GetAsync($Uri) -TimeoutSeconds $(if ($Once) { 10 } else { 0 })
            $status = [int]$response.StatusCode
            if (($status -ge 300) -and ($status -lt 400)) {
                Throw-PublicError -Status 502 -Code "redirect_denied" -Message "官方服務要求重新導向；為保護授權資訊，請回到遊戲重新取得網址。"
            }
            if (($status -eq 429) -or ($status -ge 500)) {
                Throw-PublicError -Status 502 -Code "upstream_busy" -Message "官方抽卡服務暫時忙碌，請稍後再試。"
            }
            if (-not $response.IsSuccessStatusCode) {
                Throw-PublicError -Status 502 -Code "upstream_rejected" -Message "官方抽卡服務拒絕請求，請在遊戲內重新開啟抽卡紀錄後再試。"
            }
            $responseText = Wait-HttpTask -Task $response.Content.ReadAsStringAsync()
        } catch {
            # Only a busy server or a broken connection is worth another try.
            $public = Get-PublicErrorInfo -ErrorRecord $_
            if ($public.Code -notin @("internal_error", "upstream_busy")) { throw }
            $failures++
            if ($failures -ge $maximumFailures) {
                Write-InternalErrorLog -ErrorRecord $_ -Operation "gacha_request"
                if ($public.Code -eq "upstream_busy") { throw }
                Throw-PublicError -Status 502 -Code "upstream_unreachable" -Message "無法連線至官方抽卡服務，請檢查網路後再試。"
            }
            Wait-SyncDelay -Milliseconds ([int](1000 * [Math]::Pow(2, $failures - 1)))
            continue
        } finally {
            if ($null -ne $response) { $response.Dispose() }
        }

        try {
            $payload = $responseText | ConvertFrom-Json
        } catch {
            Throw-PublicError -Status 502 -Code "invalid_upstream_response" -Message "官方抽卡服務回應格式異常，請稍後再試。"
        }
        $retcode = -1
        [void][int]::TryParse([string](Get-ObjectValue -Object $payload -Name "retcode" -Default "-1"), [ref]$retcode)
        if ($retcode -eq 0) {
            $data = Get-ObjectValue -Object $payload -Name "data" -Default $null
            if ($null -eq $data) {
                Throw-PublicError -Status 502 -Code "invalid_upstream_response" -Message "官方抽卡服務回應缺少資料。"
            }
            return $data
        }
        if ($retcode -eq -110) {
            $waits++
            if ($waits -gt $maximumWaits) {
                Throw-PublicError -Status 429 -Code "upstream_rate_limited" -Message "官方抽卡服務要求稍候，請隔一分鐘後再試。"
            }
            Send-SyncProgress -Details ([ordered]@{ phase = "waiting" })
            Wait-SyncDelay -Milliseconds ([int](1000 * [Math]::Pow(2, $waits - 1)))
            continue
        }
        if ($OptionalPool -and ($retcode -in @(-120, -102, -1))) {
            return $null
        }
        if ($retcode -in @(-100, -101, -120, -10001)) {
            Throw-PublicError -Status 401 -Code "gacha_url_expired" -Message "抽卡網址已過期或無效，請在遊戲內重新開啟抽卡紀錄後再同步。"
        }
        if ($retcode -eq -109) {
            Throw-PublicError -Status 401 -Code "gacha_url_invalid" -Message "這個網址不是抽卡紀錄頁的網址，請在遊戲內重新開啟抽卡紀錄後再同步。"
        }
        Throw-PublicError -Status 502 -Code "upstream_error" -Message "官方抽卡服務未能提供紀錄（代碼 $retcode）。"
    }
}

function Get-AnnouncedGachaPools {
    param(
        [Parameter(Mandatory = $true)][Net.Http.HttpClient]$Client,
        [Parameter(Mandatory = $true)]$Captured,
        [string[]]$KnownTypes
    )

    # Genshin's history page asks this endpoint which tabs to show. Reading it
    # picks up a banner type that a later game version adds. The other two games
    # hard-code their tabs in the page.
    if ($Captured.Game -ne "hk4e") { return @() }
    $builder = New-Object UriBuilder -ArgumentList $Captured.Uri
    $builder.Path = "/gacha_info/api/getConfigList"
    try {
        $data = Invoke-GachaPage -Client $Client -Uri $builder.Uri -Once
    } catch {
        $code = (Get-PublicErrorInfo -ErrorRecord $_).Code
        if ($code -in @("gacha_url_expired", "gacha_url_invalid", "sync_cancelled")) { throw }
        return @()
    }
    $pools = New-Object System.Collections.ArrayList
    foreach ($type in @(Get-ObjectValue -Object $data -Name "gacha_type_list" -Default @())) {
        $key = [string](Get-ObjectValue -Object $type -Name "key" -Default "")
        # 400 is the second character banner; 301 already returns its records.
        if (($key -notmatch '^[0-9]{1,6}$') -or ($key -eq "400") -or ($key -in $KnownTypes)) { continue }
        [void]$pools.Add([pscustomobject]@{ Type = $key; Optional = $true })
    }
    return @($pools.ToArray() | Select-Object -First 8)
}

function Expand-GachaItems {
    param(
        $Value,
        [AllowEmptyCollection()][System.Collections.ArrayList]$Output,
        [int]$Depth = 0
    )

    if (($null -eq $Value) -or ($Depth -gt 6)) { return }
    if ($Value -is [Array]) {
        foreach ($entry in $Value) { Expand-GachaItems -Value $entry -Output $Output -Depth ($Depth + 1) }
        return
    }
    $group = Get-ObjectValue -Object $Value -Name "item_group" -Default $null
    if ($null -ne $group) {
        Expand-GachaItems -Value $group -Output $Output -Depth ($Depth + 1)
        return
    }
    # An empty group reads as $null. It is a wrapper, not a damaged record.
    if (($null -ne $Value.PSObject.Properties["item_group"]) -and ($null -eq $Value.PSObject.Properties["id"])) { return }
    [void]$Output.Add($Value)
}

function Get-GachaPageItems {
    param($Data)

    # Star Rail 3.5 added list_v2, which nests a ten-pull in item_group arrays.
    # Requests ask for the flat list; this keeps a sync working if the server
    # ever stops offering it.
    $items = New-Object System.Collections.ArrayList
    foreach ($name in @("list", "list_v2")) {
        Expand-GachaItems -Value (Get-ObjectValue -Object $Data -Name $name -Default $null) -Output $items
        if ($items.Count -gt 0) {
            return [pscustomobject]@{ Items = $items.ToArray(); Grouped = ($name -eq "list_v2") }
        }
    }
    return [pscustomobject]@{ Items = @(); Grouped = $false }
}

function Convert-ApiItemToRecord {
    param(
        [Parameter(Mandatory = $true)]$Item,
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game,
        [Parameter(Mandatory = $true)][string]$PoolType
    )

    $apiGachaType = [string](Get-ObjectValue -Object $Item -Name "gacha_type" -Default "")
    if ([string]::IsNullOrWhiteSpace($apiGachaType)) { $apiGachaType = $PoolType }
    $uigfGachaType = [string](Get-ObjectValue -Object $Item -Name "uigf_gacha_type" -Default $apiGachaType)
    if (($Game -eq "hk4e") -and ($apiGachaType -eq "400")) {
        $uigfGachaType = "301"
    }

    $record = [pscustomobject][ordered]@{
        id = [string](Get-ObjectValue -Object $Item -Name "id" -Default "")
        item_id = [string](Get-ObjectValue -Object $Item -Name "item_id" -Default "")
        name = [string](Get-ObjectValue -Object $Item -Name "name" -Default (Get-ObjectValue -Object $Item -Name "item_name" -Default ""))
        item_type = [string](Get-ObjectValue -Object $Item -Name "item_type" -Default "")
        rank_type = [string](Get-ObjectValue -Object $Item -Name "rank_type" -Default "")
        count = [string](Get-ObjectValue -Object $Item -Name "count" -Default "1")
        time = [string](Get-ObjectValue -Object $Item -Name "time" -Default "")
        gacha_type = $apiGachaType
        uigf_gacha_type = $uigfGachaType
        op_gacha_type = [string](Get-ObjectValue -Object $Item -Name "op_gacha_type" -Default "")
        gacha_id = [string](Get-ObjectValue -Object $Item -Name "gacha_id" -Default "")
    }
    if (($Game -eq "hk4e") -and [string]::IsNullOrWhiteSpace([string]$record.item_id)) {
        try {
            $record.item_id = Get-GenshinItemId -Name ([string]$record.name)
        } catch {
            # An item newer than the bundled index must not stop the sync: the
            # record is real. It keeps its name and gets its id once the index
            # knows it (see Repair-GenshinItemIds).
            if ((Get-PublicErrorInfo -ErrorRecord $_).Code -ne "unresolved_item_id") { throw }
        }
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
                foreach ($fileName in @("output_log.txt", "output_log.txt.last", "Player.log", "Player-prev.log")) {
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

function Add-UniquePath {
    param(
        [AllowEmptyCollection()][System.Collections.ArrayList]$List,
        [hashtable]$Seen,
        $Path
    )

    $text = [string]$Path
    if ([string]::IsNullOrWhiteSpace($text) -or $Seen.ContainsKey($text)) { return }
    $Seen[$text] = $true
    [void]$List.Add($text)
}

function Resolve-GameRootToDataPaths {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Root,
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
    param(
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game,
        [string]$RegistryRoot = "Software"
    )

    $metadata = Get-StandardGameMetadata -Game $Game
    $results = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($view in @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)) {
        $baseKey = $null
        try {
            $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::CurrentUser, $view)
            foreach ($vendor in @("Cognosphere", "miHoYo", "HoYoverse")) {
                # HoYoPlay moves its keys when the launcher changes (HYP\1_0,
                # HYP\1_1, HYP\standalone\...), so look for the game ids below
                # HYP instead of naming one version.
                $pending = New-Object System.Collections.Queue
                $pending.Enqueue(@("$RegistryRoot\$vendor\HYP", 0))
                $visited = 0
                while (($pending.Count -gt 0) -and ($visited -lt 512)) {
                    $entry = $pending.Dequeue()
                    $visited++
                    $subKey = $null
                    try {
                        $subKey = $baseKey.OpenSubKey([string]$entry[0], $false)
                        if ($null -eq $subKey) { continue }
                        if (([string]$entry[0]).Split('\')[-1] -in $metadata.GameIds) {
                            $root = [string]$subKey.GetValue("GameInstallPath", "", [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                            if (-not [string]::IsNullOrWhiteSpace($root)) {
                                foreach ($dataPath in @(Resolve-GameRootToDataPaths -Root $root -Game $Game)) {
                                    Add-UniquePath -List $results -Seen $seen -Path $dataPath
                                }
                            }
                        }
                        if ([int]$entry[1] -lt 6) {
                            foreach ($name in $subKey.GetSubKeyNames()) {
                                $pending.Enqueue(@("$($entry[0])\$name", ([int]$entry[1] + 1)))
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
    $seenRoots = @{}
    foreach ($environmentName in @("ProgramFiles", "ProgramFiles(x86)")) {
        $programFiles = [Environment]::GetEnvironmentVariable($environmentName)
        if (-not [string]::IsNullOrWhiteSpace($programFiles)) {
            Add-UniquePath -List $searchRoots -Seen $seenRoots -Path (Join-Path $programFiles "HoYoPlay\games")
            Add-UniquePath -List $searchRoots -Seen $seenRoots -Path $programFiles
        }
    }
    foreach ($drive in [IO.DriveInfo]::GetDrives()) {
        # Skip network and empty removable drives: probing them can stall.
        try { if (($drive.DriveType -ne [IO.DriveType]::Fixed) -or (-not $drive.IsReady)) { continue } } catch { continue }
        foreach ($folder in @("HoYoPlay\games", "Games\HoYoPlay\games", "Program Files\HoYoPlay\games", "Program Files")) {
            Add-UniquePath -List $searchRoots -Seen $seenRoots -Path (Join-Path $drive.RootDirectory.FullName $folder)
        }
    }

    $results = New-Object System.Collections.ArrayList
    $seen = @{}
    # Each source may return nothing, one path, or several. Joining two bare
    # function results with "+" gives $null or one long string, never a list.
    foreach ($dataPath in @(Get-RunningGameDataPaths -Game $Game)) {
        Add-UniquePath -List $results -Seen $seen -Path $dataPath
    }
    foreach ($dataPath in @(Get-HypRegisteredDataPaths -Game $Game)) {
        Add-UniquePath -List $results -Seen $seen -Path $dataPath
    }
    $overrideRoots = [Environment]::GetEnvironmentVariable("STARDUST_GAME_ROOTS", "Process")
    if (-not [string]::IsNullOrWhiteSpace($overrideRoots)) {
        foreach ($overrideRoot in $overrideRoots.Split(';')) {
            foreach ($dataPath in @(Resolve-GameRootToDataPaths -Root $overrideRoot -Game $Game)) {
                Add-UniquePath -List $results -Seen $seen -Path $dataPath
            }
        }
    }
    foreach ($root in $searchRoots) {
        foreach ($relativePath in $relativePaths) {
            try { $candidate = [IO.Path]::GetFullPath((Join-Path $root $relativePath)) } catch { continue }
            if (Test-Path -LiteralPath $candidate -PathType Container) {
                Add-UniquePath -List $results -Seen $seen -Path $candidate
            }
        }
    }
    return @($results.ToArray())
}

function Read-SharedFileRange {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [long]$Offset = 0,
        [Parameter(Mandatory = $true)][long]$MaximumBytes
    )

    # The game keeps these files open and Chromium may rename or delete them
    # while they are read, so share every kind of access.
    $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
    try {
        if ($Offset -lt 0) { $Offset = [Math]::Max(0L, $stream.Length + $Offset) }
        [void]$stream.Seek($Offset, [IO.SeekOrigin]::Begin)
        $length = [int][Math]::Max(0L, [Math]::Min($MaximumBytes, $stream.Length - $Offset))
        $buffer = New-Object byte[] $length
        $filled = 0
        while ($filled -lt $length) {
            $read = $stream.Read($buffer, $filled, $length - $filled)
            if ($read -le 0) { break }
            $filled += $read
        }
        if ($filled -lt $length) {
            $actual = New-Object byte[] $filled
            [Array]::Copy($buffer, $actual, $filled)
            $buffer = $actual
        }
        return ,$buffer
    } finally {
        $stream.Dispose()
    }
}

function Read-BoundedFileSampleText {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [long]$MaximumBytes = 32MB
    )

    # Install paths are logged at startup and links are logged last, so a file
    # over the limit is sampled from both ends, favouring the end.
    $length = (Get-Item -LiteralPath $Path).Length
    if ($length -le $MaximumBytes) {
        return [Text.Encoding]::UTF8.GetString((Read-SharedFileRange -Path $Path -MaximumBytes $MaximumBytes))
    }
    $headBytes = [long][Math]::Floor($MaximumBytes / 4)
    $tailBytes = $MaximumBytes - $headBytes
    $head = [Text.Encoding]::UTF8.GetString((Read-SharedFileRange -Path $Path -MaximumBytes $headBytes))
    $tail = [Text.Encoding]::UTF8.GetString((Read-SharedFileRange -Path $Path -Offset (-1 * $tailBytes) -MaximumBytes $tailBytes))
    return "$head`n$tail"
}

function Get-ValidatedDataPathsFromLog {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game
    )

    $metadata = Get-StandardGameMetadata -Game $Game
    $results = New-Object System.Collections.ArrayList
    $seen = @{}
    $pattern = '(?i)(?<path>[a-z]:[\\/][^''"\r\n<>]{1,260}?_Data)(?=[\\/])'
    foreach ($match in @([regex]::Matches($Text, $pattern) | Select-Object -First 32)) {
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

function Get-WebCacheDirectories {
    param([AllowEmptyCollection()][string[]]$DataPaths)

    $results = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($dataPath in @($DataPaths | Select-Object -First 12)) {
        if ([string]::IsNullOrWhiteSpace($dataPath)) { continue }
        $webCaches = Join-Path $dataPath "webCaches"
        if (-not (Test-Path -LiteralPath $webCaches -PathType Container)) { continue }

        # Every webview version keeps its own folder and old ones stay behind.
        $roots = New-Object System.Collections.ArrayList
        foreach ($directory in @(Get-ChildItem -LiteralPath $webCaches -Directory -ErrorAction SilentlyContinue |
            Sort-Object -Property @(
                @{ Expression = {
                    $version = New-Object Version 0, 0
                    if ([Version]::TryParse($_.Name, [ref]$version)) { $version } else { New-Object Version 0, 0 }
                }; Descending = $true },
                @{ Expression = { $_.LastWriteTimeUtc }; Descending = $true }
            ) | Select-Object -First 8)) {
            [void]$roots.Add($directory.FullName)
        }
        [void]$roots.Add($webCaches)

        foreach ($root in $roots) {
            foreach ($relativeCache in @("Cache\Cache_Data", "Default\Cache\Cache_Data")) {
                $candidate = Join-Path $root $relativeCache
                if (Test-Path -LiteralPath $candidate -PathType Container) {
                    Add-UniquePath -List $results -Seen $seen -Path $candidate
                }
            }
        }
    }
    return @($results.ToArray())
}

function ConvertFrom-ChromiumTime {
    param([long]$Microseconds)

    # Chromium counts microseconds since 1601-01-01 UTC; FILETIME uses 100 ns.
    if (($Microseconds -lt 13000000000000000) -or ($Microseconds -gt 20000000000000000)) { return $null }
    $value = [DateTime]::FromFileTimeUtc($Microseconds * 10)
    if ($value -gt [DateTime]::UtcNow.AddDays(1)) { return $null }
    return $value
}

function Get-ChromiumEntryTime {
    param(
        [Parameter(Mandatory = $true)]$BlockFile,
        [Parameter(Mandatory = $true)][int]$Offset,
        [AllowEmptyCollection()][object[]]$IndexFiles
    )

    # Block-file layout: an 8 KB header, then equal blocks. An entry record is a
    # 256-byte block with creation_time at +24, key_len at +32, the address of a
    # long key at +36 and a short key stored inline from +96.
    $header = 8192
    if (($Offset -lt $header) -or ($BlockFile.BlockSize -le 0)) { return $null }
    $block = [int][Math]::Floor(($Offset - $header) / $BlockFile.BlockSize)

    if ($BlockFile.BlockSize -eq 256) {
        for ($back = 0; ($back -le 3) -and ($back -le $block); $back++) {
            $start = $header + (($block - $back) * 256)
            $keyLength = [BitConverter]::ToInt32($BlockFile.Bytes, $start + 32)
            if (($keyLength -le 0) -or ($keyLength -gt 928) -or
                ([BitConverter]::ToUInt32($BlockFile.Bytes, $start + 36) -ne 0) -or
                ($Offset -lt ($start + 96)) -or ($Offset -ge ($start + 96 + $keyLength))) {
                continue
            }
            $time = ConvertFrom-ChromiumTime -Microseconds ([BitConverter]::ToInt64($BlockFile.Bytes, $start + 24))
            if ($null -ne $time) { return $time }
        }
        return $null
    }

    # A long key lives in a 1 KB or 4 KB block file. Its entry record holds the
    # address: file type and block count, file number, then the first block.
    $typeBits = switch ($BlockFile.BlockSize) { 1024 { 0xB0 } 4096 { 0xC0 } default { 0 } }
    if ($typeBits -eq 0) { return $null }
    for ($back = 0; ($back -le 3) -and ($back -le $block); $back++) {
        $firstBlock = $block - $back
        for ($extraBlocks = $back; $extraBlocks -le 3; $extraBlocks++) {
            $address = New-Object string -ArgumentList (,[char[]]@(($firstBlock -band 0xFF), (($firstBlock -shr 8) -band 0xFF), $BlockFile.Number, ($typeBits -bor $extraBlocks)))
            foreach ($indexFile in $IndexFiles) {
                $position = $indexFile.Text.IndexOf($address, $header, [StringComparison]::Ordinal)
                while ($position -ge 0) {
                    if ((($position - $header) % 256) -eq 36) {
                        $time = ConvertFrom-ChromiumTime -Microseconds ([BitConverter]::ToInt64($indexFile.Bytes, $position - 12))
                        if ($null -ne $time) { return $time }
                    }
                    $position = $indexFile.Text.IndexOf($address, $position + 1, [StringComparison]::Ordinal)
                }
            }
        }
    }
    return $null
}

function Find-GachaUrlsInText {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game,
        [int]$Maximum = 4,
        [switch]$Raw
    )

    if ($Text.IndexOf("authkey", [StringComparison]::OrdinalIgnoreCase) -lt 0) { return @() }
    # Binary cache files keep plain URLs, and their offsets must stay valid.
    $searchText = $Text
    if (-not $Raw) {
        $searchText = $Text.Replace('\/', '/').Replace('\u0026', '&').Replace('\x26', '&').Replace('&amp;', '&')
    }
    # Printable ASCII except quotes, angle brackets and backslash. IgnoreCase must
    # stay off: with it, .NET widens large ranges by case pairs and drops "k".
    $regex = New-Object Text.RegularExpressions.Regex -ArgumentList @(
        'https://[\x21\x23-\x26\x28-\x3B\x3D\x3F-\x5B\x5D-\x7E]{10,8192}',
        [Text.RegularExpressions.RegexOptions]::CultureInvariant,
        ([TimeSpan]::FromSeconds(5))
    )
    try {
        $urlMatches = $regex.Matches($searchText)
        $matchCount = $urlMatches.Count
    } catch {
        return @()
    }

    # The newest text comes last. One link appears many times because every tab
    # and page repeats it: keep each authkey once, with the places it was seen.
    $results = New-Object System.Collections.ArrayList
    $byKey = @{}
    for ($index = $matchCount - 1; $index -ge 0; $index--) {
        $match = $urlMatches[$index]
        $keyMatch = [regex]::Match($match.Value, '(?i)[?&]authkey=([^&#]+)')
        if (-not $keyMatch.Success) { continue }
        $authKey = $keyMatch.Groups[1].Value
        if ($byKey.ContainsKey($authKey)) {
            if ($byKey[$authKey].Offsets.Count -lt 8) { [void]$byKey[$authKey].Offsets.Add([int]$match.Index) }
            continue
        }
        if ($results.Count -ge $Maximum) { continue }
        try {
            $captured = Resolve-CapturedGachaUrl -Url $match.Value.TrimEnd('.', ',', ';', '}', ']', ')') -RequestedGame $Game
        } catch {
            continue
        }
        $offsets = New-Object System.Collections.ArrayList
        [void]$offsets.Add([int]$match.Index)
        $byKey[$authKey] = [pscustomobject]@{ Captured = $captured; Offsets = $offsets }
        [void]$results.Add($byKey[$authKey])
    }
    return @($results.ToArray())
}

function Read-WebCacheFile {
    param(
        [Parameter(Mandatory = $true)][IO.FileInfo]$File,
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game,
        [Parameter(Mandatory = $true)][long]$MaximumBytes,
        [string]$DiagnosticId = ""
    )

    try {
        $bytes = Read-SharedFileRange -Path $File.FullName -MaximumBytes $MaximumBytes
    } catch {
        Write-RunLog -Level Warning -Event "sync.discovery.cache_read_failed" -DiagnosticId $DiagnosticId -Game $Game -Code $_.Exception.GetType().Name -Details ([ordered]@{
            fileRole = $File.Name
        })
        return $null
    }
    $entry = [pscustomobject]@{
        Name = $File.Name
        Bytes = $bytes
        # ISO-8859-1 maps each byte to one character: text offsets are byte offsets.
        Text = [Text.Encoding]::GetEncoding(28591).GetString($bytes)
        BlockSize = 0
        Number = 0
    }
    if (($File.Name -match '^data_') -and ($bytes.Length -gt 8192) -and ([BitConverter]::ToUInt32($bytes, 0) -eq 3238316739)) {
        # Block-file magic 0xC104CAC3, then version, file number and block size.
        $entry.Number = [int][BitConverter]::ToInt16($bytes, 8)
        $entry.BlockSize = [BitConverter]::ToInt32($bytes, 12)
    }
    return $entry
}

function Get-CacheDirectoryGachaUrls {
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game,
        [Parameter(Mandatory = $true)][long]$MaximumBytes,
        [string]$DiagnosticId = ""
    )

    $results = New-Object System.Collections.ArrayList
    $filesRead = 0
    $remaining = $MaximumBytes
    $files = @(Get-ChildItem -LiteralPath $Directory -File -ErrorAction SilentlyContinue)
    $blockFiles = @($files | Where-Object { $_.Name -match '^data_[0-9]{1,3}$' } | Sort-Object Name)
    # Response bodies seldom hold a link, but a future webview may keep its keys
    # in other files, so the newest small ones are the fallback.
    $otherFiles = @($files | Where-Object { ($_.Name -notmatch '^(?:data_[0-9]{1,3}|index)$') -and ($_.Length -le 4MB) } |
        Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 24)

    foreach ($group in @("block", "other")) {
        if (($group -eq "other") -and ($results.Count -gt 0)) { break }
        $loaded = New-Object System.Collections.ArrayList
        foreach ($file in $(if ($group -eq "block") { $blockFiles } else { $otherFiles })) {
            if ($remaining -le 0) { break }
            $entry = Read-WebCacheFile -File $file -Game $Game -MaximumBytes ([Math]::Min(64MB, $remaining)) -DiagnosticId $DiagnosticId
            if ($null -eq $entry) { continue }
            $filesRead++
            $remaining -= $entry.Bytes.Length
            [void]$loaded.Add($entry)
        }

        $indexFiles = @($loaded | Where-Object { $_.BlockSize -eq 256 })
        foreach ($source in $loaded) {
            foreach ($found in @(Find-GachaUrlsInText -Text $source.Text -Game $Game -Maximum 64 -Raw)) {
                $observedAt = $null
                foreach ($offset in $found.Offsets) {
                    $observedAt = Get-ChromiumEntryTime -BlockFile $source -Offset $offset -IndexFiles $indexFiles
                    if ($null -ne $observedAt) { break }
                }
                [void]$results.Add([pscustomobject]@{
                    Captured = $found.Captured
                    ObservedAt = if ($null -ne $observedAt) { $observedAt } else { [DateTime]::MinValue }
                    TimeKnown = ($null -ne $observedAt)
                    SourceKind = "web_cache"
                    FileRole = $source.Name
                })
            }
        }
    }
    return [pscustomobject]@{
        Candidates = @($results.ToArray())
        Files = $filesRead
        Bytes = ($MaximumBytes - $remaining)
    }
}

function Find-GachaUrlCandidates {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("hk4e", "hkrpg", "nap")][string]$Game,
        [string]$DiagnosticId = ""
    )

    $logs = @(Get-StandardGameLogs -Game $Game)
    $dataPaths = New-Object System.Collections.ArrayList
    $seenDataPaths = @{}
    $found = New-Object System.Collections.ArrayList
    $remainingBudget = 384MB
    Write-RunLog -Level Info -Event "sync.discovery.started" -DiagnosticId $DiagnosticId -Game $Game -Details ([ordered]@{
        logsSeen = $logs.Count
    })

    foreach ($log in $logs) {
        if ($remainingBudget -le 0) { break }
        $limit = [Math]::Min(32MB, $remainingBudget)
        try {
            $text = Read-BoundedFileSampleText -Path $log.FullName -MaximumBytes $limit
        } catch {
            Write-RunLog -Level Warning -Event "sync.discovery.log_read_failed" -DiagnosticId $DiagnosticId -Game $Game -Code $_.Exception.GetType().Name -Details ([ordered]@{
                fileRole = $log.Name
            })
            continue
        }
        $remainingBudget -= [Math]::Min([long]$log.Length, [long]$limit)

        foreach ($match in @(Find-GachaUrlsInText -Text $text -Game $Game)) {
            # A log line has no usable time of its own. The last write is the
            # latest moment the link can have been opened.
            [void]$found.Add([pscustomobject]@{
                Captured = $match.Captured
                ObservedAt = $log.LastWriteTimeUtc
                TimeKnown = $false
                SourceKind = "player_log"
                FileRole = $log.Name
            })
        }
        foreach ($dataPath in @(Get-ValidatedDataPathsFromLog -Text $text -Game $Game)) {
            Add-UniquePath -List $dataPaths -Seen $seenDataPaths -Path $dataPath
        }
    }

    foreach ($dataPath in @(Get-DefaultInstallDataPaths -Game $Game)) {
        Add-UniquePath -List $dataPaths -Seen $seenDataPaths -Path $dataPath
    }
    foreach ($dataPath in $dataPaths) {
        $parentLeaf = [IO.Path]::GetFileName((Split-Path -Parent $dataPath).TrimEnd('\', '/'))
        $leaf = [IO.Path]::GetFileName($dataPath.TrimEnd('\', '/'))
        Write-RunLog -Level Debug -Event "sync.discovery.data_path" -DiagnosticId $DiagnosticId -Game $Game -Details ([ordered]@{
            location = "$parentLeaf\$leaf"
        })
    }

    $cacheFileCount = 0
    foreach ($directory in @(Get-WebCacheDirectories -DataPaths @($dataPaths.ToArray()))) {
        if ($remainingBudget -le 0) { break }
        $cache = Get-CacheDirectoryGachaUrls -Directory $directory -Game $Game -MaximumBytes $remainingBudget -DiagnosticId $DiagnosticId
        $remainingBudget -= $cache.Bytes
        $cacheFileCount += $cache.Files
        foreach ($candidate in @($cache.Candidates)) { [void]$found.Add($candidate) }
    }

    # The same link is usually in the log and in the cache. Keep one copy of
    # each, preferring the cache's exact creation time over the log's bound.
    $byAuthKey = @{}
    foreach ($candidate in $found) {
        $authKey = [string](Get-ObjectValue -Object $candidate.Captured.Query -Name "authkey" -Default "")
        if ((-not $byAuthKey.ContainsKey($authKey)) -or ($candidate.TimeKnown -and (-not $byAuthKey[$authKey].TimeKnown))) {
            $byAuthKey[$authKey] = $candidate
        }
    }
    $candidates = @($byAuthKey.Values | Sort-Object -Property ObservedAt -Descending | Select-Object -First 8)

    $details = [ordered]@{
        logsSeen = $logs.Count
        dataPathsSeen = $dataPaths.Count
        cacheFilesSeen = $cacheFileCount
        linksSeen = $byAuthKey.Count
    }
    if ($candidates.Count -gt 0) {
        $details["sourceKind"] = $candidates[0].SourceKind
        $details["fileRole"] = $candidates[0].FileRole
        if ($candidates[0].ObservedAt.Year -gt 2000) {
            $details["newestAgeHours"] = [Math]::Round(([DateTime]::UtcNow - $candidates[0].ObservedAt).TotalHours, 1)
        }
        Write-RunLog -Level Info -Event "sync.discovery.matched" -DiagnosticId $DiagnosticId -Game $Game -Details $details
    } else {
        Write-RunLog -Level Warning -Event "sync.discovery.not_found" -DiagnosticId $DiagnosticId -Game $Game -Code "gacha_url_not_found" -Details $details
    }
    return [pscustomobject]@{
        Candidates = $candidates
        # Logs outlive an uninstalled game, so only its folder counts.
        GameSeen = ($dataPaths.Count -gt 0)
    }
}

function Throw-NoLinkFound {
    param([bool]$ScanFailed, [bool]$GameSeen)

    if ($ScanFailed) {
        Throw-PublicError -Status 500 -Code "discovery_failed" -Message "搜尋遊戲紀錄時發生錯誤，請下載診斷記錄回報。手動貼上抽卡紀錄頁的網址仍然可以同步。"
    }
    if (-not $GameSeen) {
        Throw-PublicError -Status 404 -Code "game_not_found" -Message "在這台電腦找不到這款遊戲的安裝位置或紀錄檔。請先啟動一次遊戲並開啟抽卡紀錄頁；手動貼上網址也可以同步。"
    }
    Throw-PublicError -Status 404 -Code "gacha_url_not_found" -Message "找到了遊戲，但紀錄與快取中沒有抽卡網址。請在遊戲內開啟抽卡紀錄頁（等記錄顯示出來）後再試一次；手動貼上網址也可以同步。"
}

function Throw-LinkRefused {
    param(
        [Parameter(Mandatory = $true)]$Info,
        [Parameter(Mandatory = $true)]$Candidate
    )

    $message = [string]$Info.Message
    if (($Candidate.SourceKind -ne "manual") -and ($Candidate.ObservedAt.Year -gt 2000)) {
        $opened = $Candidate.ObservedAt.ToLocalTime().ToString("yyyy/MM/dd HH:mm", [Globalization.CultureInfo]::InvariantCulture)
        $message = "找到的抽卡網址已過期（最近一次約在 $opened 開啟，網址只有 24 小時效期）。請在遊戲內重新開啟抽卡紀錄，再回來試一次。"
    }
    Throw-PublicError -Status ([int]$Info.Status) -Code ([string]$Info.Code) -Message $message
}

function Get-LinkAccount {
    param(
        [Parameter(Mandatory = $true)]$Client,
        [Parameter(Mandatory = $true)]$Captured
    )

    # Any answer proves that the link works. The first record names the account;
    # an account that never pulled has none.
    foreach ($pool in @(Get-GachaPools -Game $Captured.Game | Where-Object { -not $_.Optional })) {
        $alias = [string](Get-ObjectValue -Object $pool -Name "Alias" -Default "")
        $uri = New-GachaPageUri -Captured $Captured -PoolType $pool.Type -PoolAlias $alias -EndId "0"
        $items = (Get-GachaPageItems -Data (Invoke-GachaPage -Client $Client -Uri $uri -Once)).Items
        if ($items.Count -gt 0) { return [string](Get-ObjectValue -Object $items[0] -Name "uid" -Default "") }
        Wait-SyncDelay -Milliseconds 120
    }
    return ""
}

function New-ShareableGachaUrl {
    param([Parameter(Mandatory = $true)]$Captured)

    # The game's own link also describes the computer it runs on. Other tools
    # need only this part.
    $query = @{}
    foreach ($name in @("authkey", "authkey_ver", "sign_type", "auth_appid", "game_biz", "lang", "region")) {
        $value = [string](Get-ObjectValue -Object $Captured.Query -Name $name -Default "")
        if ($value) { $query[$name] = $value }
    }
    $builder = New-Object UriBuilder -ArgumentList (ConvertTo-OfficialGachaApiUri -SourceUri $Captured.Uri -Game $Captured.Game)
    $builder.Query = ConvertTo-QueryString -Values $query
    return $builder.Uri.AbsoluteUri
}

function Set-ClipboardSecret {
    param([Parameter(Mandatory = $true)][string]$Text)

    # Windows can keep a history of the clipboard (Win+V) and send it to other
    # devices. These formats ask it, and other clipboard tools, to leave this out.
    Add-Type -AssemblyName System.Windows.Forms
    $data = New-Object Windows.Forms.DataObject
    $data.SetData([Windows.Forms.DataFormats]::UnicodeText, $Text)
    foreach ($format in @("ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory", "CanUploadToCloudClipboard")) {
        $data.SetData($format, (New-Object IO.MemoryStream -ArgumentList (,(New-Object byte[] 4))))
    }
    try {
        [Windows.Forms.Clipboard]::SetDataObject($data, $true, 10, 100)
    } catch {
        Write-InternalErrorLog -ErrorRecord $_ -Operation "clipboard"
        Throw-PublicError -Status 503 -Code "clipboard_unavailable" -Message "剪貼簿正被其他程式使用，請再試一次。"
    }
}

function Copy-GachaLink {
    param(
        [Parameter(Mandatory = $true)][string]$Game,
        [string]$DiagnosticId = ""
    )

    # The link goes to the clipboard from here. The page, the log and the answer
    # to the request never hold it.
    try {
        $discovery = Find-GachaUrlCandidates -Game $Game -DiagnosticId $DiagnosticId
    } catch {
        Write-InternalErrorLog -ErrorRecord $_ -Operation "discovery" -DiagnosticId $DiagnosticId -Game $Game
        Throw-NoLinkFound -ScanFailed $true
    }
    if (@($discovery.Candidates).Count -eq 0) { Throw-NoLinkFound -GameSeen $discovery.GameSeen }

    $refused = $null
    $client = New-PrivateHttpClient
    try {
        foreach ($candidate in $discovery.Candidates) {
            try {
                $uid = Get-LinkAccount -Client $client -Captured $candidate.Captured
            } catch {
                $info = Get-PublicErrorInfo -ErrorRecord $_
                if ($info.Code -notin @("gacha_url_expired", "gacha_url_invalid")) { throw }
                if ($null -eq $refused) { $refused = [pscustomobject]@{ Info = $info; Candidate = $candidate } }
                continue
            }
            Set-ClipboardSecret -Text (New-ShareableGachaUrl -Captured $candidate.Captured)
            Write-RunLog -Level Info -Event "link.copied" -DiagnosticId $DiagnosticId -Game $Game -Details ([ordered]@{
                ageHours = [Math]::Round(([DateTime]::UtcNow - $candidate.ObservedAt).TotalHours, 1)
            })
            return [pscustomobject][ordered]@{
                ok = $true
                game = $Game
                uid = $uid
                expiresAt = $candidate.ObservedAt.AddHours(24).ToString("o")
            }
        }
    } finally {
        $client.Dispose()
    }
    Throw-LinkRefused -Info $refused.Info -Candidate $refused.Candidate
}

function Read-GachaPool {
    param(
        [Parameter(Mandatory = $true)]$Client,
        [Parameter(Mandatory = $true)]$Captured,
        [Parameter(Mandatory = $true)]$Pool,
        [Parameter(Mandatory = $true)][hashtable]$Known,
        [Parameter(Mandatory = $true)][hashtable]$SkipAccounts,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Progress,
        [switch]$FullScan
    )

    $game = [string]$Captured.Game
    $alias = [string](Get-ObjectValue -Object $Pool -Name "Alias" -Default "")
    $records = New-Object System.Collections.ArrayList
    $poolKeys = @{}
    $accounts = @{}
    $timezone = $null
    $useFallback = $false
    $skipped = $false
    $endId = "0"
    $pages = 0
    $alreadyFetched = [int]$Progress["fetched"]
    for ($page = 1; ($page -le 2000) -and (-not $skipped); $page++) {
        if ($page -gt 1) { Wait-SyncDelay -Milliseconds 120 } else { Assert-SyncClientConnected }
        $canFallBack = ($page -eq 1) -and ($alias -ne "")
        $pageUri = New-GachaPageUri -Captured $Captured -PoolType $Pool.Type -PoolAlias $alias -EndId $endId -Fallback:$useFallback
        $data = Invoke-GachaPage -Client $Client -Uri $pageUri -OptionalPool:([bool]$Pool.Optional -or $canFallBack)
        $batch = Get-GachaPageItems -Data $data
        if ($canFallBack -and ($batch.Items.Count -eq 0)) {
            # Some game versions only answer to the short code.
            $useFallback = $true
            $pageUri = New-GachaPageUri -Captured $Captured -PoolType $Pool.Type -EndId $endId -Fallback
            $data = Invoke-GachaPage -Client $Client -Uri $pageUri -OptionalPool:([bool]$Pool.Optional)
            $batch = Get-GachaPageItems -Data $data
        }
        $pages++
        if ($null -eq $timezone) { $timezone = Get-ObjectValue -Object $data -Name "region_time_zone" -Default $null }

        $pageHadNew = $false
        $lastId = ""
        foreach ($item in $batch.Items) {
            $uid = [string](Get-ObjectValue -Object $item -Name "uid" -Default "")
            $id = [string](Get-ObjectValue -Object $item -Name "id" -Default "")
            if ([string]::IsNullOrWhiteSpace($uid) -or [string]::IsNullOrWhiteSpace($id)) {
                Throw-PublicError -Status 502 -Code "invalid_upstream_record" -Message "官方抽卡服務回傳了不完整的紀錄。"
            }
            $accounts[$uid] = $true
            if ($SkipAccounts.ContainsKey($uid)) {
                $skipped = $true
                break
            }
            $lastId = $id
            $key = "$uid|$id"
            if ($Known.ContainsKey($key) -or $poolKeys.ContainsKey($key)) { continue }
            $poolKeys[$key] = $true
            [void]$records.Add([pscustomobject]@{
                Uid = $uid
                Record = Convert-ApiItemToRecord -Item $item -Game $game -PoolType ([string]$Pool.Type)
            })
            $pageHadNew = $true
        }
        if ($skipped) { break }

        $Progress["page"] = $page
        $Progress["fetched"] = $alreadyFetched + $records.Count
        Send-SyncProgress -Details $Progress
        if ($batch.Items.Count -eq 0) { break }
        # Records arrive newest first, so a page of known records means the rest
        # is stored already. A full scan reads on to fill gaps left by imports.
        if ((-not $pageHadNew) -and (-not $FullScan)) { break }
        if ($lastId -eq $endId) { break }
        $endId = $lastId
        if (($batch.Items.Count -lt 20) -and (-not $batch.Grouped)) { break }
        if ($records.Count -gt 100000) {
            Throw-PublicError -Status 413 -Code "sync_too_large" -Message "本次同步紀錄超過安全上限，請先匯入既有備份再重試。"
        }
    }
    return [pscustomobject]@{
        Records = $records.ToArray()
        Accounts = @($accounts.Keys)
        Timezone = $timezone
        Skipped = $skipped
        Pages = $pages
    }
}

function Sync-OneGame {
    param(
        [Parameter(Mandatory = $true)]$Captured,
        [Parameter(Mandatory = $true)]$BaseArchive,
        [hashtable]$SkipAccounts = @{},
        [switch]$FullScan
    )

    $game = [string]$Captured.Game
    $known = @{}
    foreach ($account in @($BaseArchive.$game)) {
        $accountUid = [string]$account.uid
        foreach ($record in @($account.list)) {
            # Re-fetch unresolved Genshin records in the forced supported
            # language so a later sync can repair archives from any locale.
            if (($game -eq "hk4e") -and [string]::IsNullOrWhiteSpace([string]$record.item_id)) { continue }
            $known["$accountUid|$([string]$record.id)"] = $true
        }
    }

    $accountLists = @{}
    $accounts = @{}
    $timezone = $null
    $newCount = 0
    $pageCount = 0
    $unresolved = 0
    $skipped = $false
    $failure = $null
    $client = New-PrivateHttpClient
    try {
        $pools = @(Get-GachaPools -Game $game)
        $pools = @($pools) + @(Get-AnnouncedGachaPools -Client $client -Captured $Captured -KnownTypes @($pools | ForEach-Object { $_.Type }))
        $poolIndex = 0
        foreach ($pool in $pools) {
            $poolIndex++
            $progress = [ordered]@{
                phase = "fetch"
                game = $game
                pool = [string]$pool.Type
                poolIndex = $poolIndex
                poolCount = $pools.Count
                page = 0
                fetched = $newCount
            }
            Send-SyncProgress -Details $progress
            try {
                $read = Read-GachaPool -Client $client -Captured $Captured -Pool $pool -Known $known -SkipAccounts $SkipAccounts -Progress $progress -FullScan:$FullScan
            } catch {
                $failure = Get-PublicErrorInfo -ErrorRecord $_
                if (($failure.Code -eq "sync_cancelled") -or ($newCount -eq 0)) { throw }
                # The pools before this one are complete, so keep them. This one
                # is dropped as a whole: storing only its newest pages would end
                # the next sync early and leave a permanent gap.
                Write-InternalErrorLog -ErrorRecord $_ -Operation "pool_$($pool.Type)" -Game $game
                break
            }
            $pageCount += $read.Pages
            foreach ($uid in $read.Accounts) { $accounts[[string]$uid] = $true }
            if ($null -eq $timezone) { $timezone = $read.Timezone }
            if ($read.Skipped) {
                $skipped = $true
                break
            }
            foreach ($entry in $read.Records) {
                if (-not $accountLists.ContainsKey($entry.Uid)) {
                    $accountLists[$entry.Uid] = New-Object System.Collections.ArrayList
                }
                [void]$accountLists[$entry.Uid].Add($entry.Record)
                if ([string]::IsNullOrWhiteSpace([string]$entry.Record.item_id)) { $unresolved++ }
                $newCount++
            }
        }
    } finally {
        $client.Dispose()
    }

    $offset = 0
    if (($null -eq $timezone) -or (-not [int]::TryParse([string]$timezone, [ref]$offset)) -or ($offset -lt -12) -or ($offset -gt 14)) {
        $offset = Get-RegionTimezone -Region ([string]$Captured.Region)
    }
    $archiveLanguage = [string]$Captured.Lang
    if ($game -eq "hk4e") {
        $archiveLanguage = if ($Captured.Uri.DnsSafeHost.EndsWith(".mihoyo.com", [StringComparison]::OrdinalIgnoreCase)) { "zh-cn" } else { "zh-tw" }
    }
    $incoming = New-EmptyArchive
    $incomingAccounts = New-Object System.Collections.ArrayList
    foreach ($uid in @($accountLists.Keys | Sort-Object)) {
        [void]$incomingAccounts.Add([pscustomobject][ordered]@{
            uid = [string]$uid
            timezone = $offset
            lang = $archiveLanguage
            list = @(Sort-RecordList -Records @($accountLists[$uid].ToArray()))
        })
    }
    $incoming.$game = @($incomingAccounts.ToArray())
    return [pscustomobject][ordered]@{
        Archive = $incoming
        Game = $game
        Accounts = @($accounts.Keys)
        NewRecords = $newCount
        Pages = $pageCount
        Unresolved = $unresolved
        Skipped = $skipped
        Failure = $failure
    }
}

function Invoke-GameSync {
    param(
        [Parameter(Mandatory = $true)][string]$Game,
        [Parameter(Mandatory = $true)][object[]]$Candidates,
        [Parameter(Mandatory = $true)]$BaseArchive,
        [switch]$FullScan,
        [string]$DiagnosticId = ""
    )

    $working = $BaseArchive
    $accounts = @{}
    $added = 0
    $pages = 0
    $unresolved = 0
    $succeeded = 0
    $extraChecks = 0
    $problem = $null
    $refused = $null
    foreach ($candidate in $Candidates) {
        $authKey = [string](Get-ObjectValue -Object $candidate.Captured.Query -Name "authkey" -Default "")
        if ($succeeded -gt 0) {
            # A link lives for 24 hours. Another one from that time may belong to
            # a second account of the same game, so check a few of them as well.
            if ($extraChecks -ge 3) { break }
            if (([DateTime]::UtcNow - $candidate.ObservedAt).TotalHours -gt 24) { continue }
            if ($script:LinkAccounts.ContainsKey($authKey) -and $accounts.ContainsKey([string]$script:LinkAccounts[$authKey])) { continue }
            $extraChecks++
        }

        try {
            $sync = Sync-OneGame -Captured $candidate.Captured -BaseArchive $working -SkipAccounts $accounts -FullScan:$FullScan
        } catch {
            $info = Get-PublicErrorInfo -ErrorRecord $_
            if ($info.Code -eq "sync_cancelled") { throw }
            Write-InternalErrorLog -ErrorRecord $_ -Operation "sync_link" -DiagnosticId $DiagnosticId -Game $Game
            Write-RunLog -Level Warning -Event "sync.link.failed" -DiagnosticId $DiagnosticId -Game $Game -Code $info.Code -Details ([ordered]@{
                sourceKind = [string]$candidate.SourceKind
                extraLink = ($succeeded -gt 0)
            })
            if ($info.Code -in @("gacha_url_expired", "gacha_url_invalid")) {
                if ($null -eq $refused) { $refused = [pscustomobject]@{ Info = $info; Candidate = $candidate } }
                continue
            }
            if ($succeeded -eq 0) { throw }
            $problem = $info
            continue
        }

        foreach ($uid in $sync.Accounts) {
            $accounts[[string]$uid] = $true
            $script:LinkAccounts[$authKey] = [string]$uid
        }
        $pages += [int]$sync.Pages
        if ($sync.Skipped) { continue }
        $succeeded++
        $unresolved += [int]$sync.Unresolved
        if ($null -ne $sync.Failure) { $problem = $sync.Failure }
        if ([int]$sync.NewRecords -gt 0) {
            $merge = Merge-UigfArchives -Base $working -Incoming $sync.Archive
            $working = $merge.Archive
            $added += [int]$merge.Added
        }
    }

    if ($succeeded -eq 0) { Throw-LinkRefused -Info $refused.Info -Candidate $refused.Candidate }

    $result = [ordered]@{
        game = $Game
        status = if ($null -eq $problem) { "synced" } else { "partial" }
        added = $added
        pages = $pages
        accounts = $accounts.Count
        unresolved = $unresolved
    }
    if ($null -ne $problem) {
        $result["error"] = [pscustomobject][ordered]@{ code = [string]$problem.Code; message = [string]$problem.Message }
    }
    Write-RunLog -Level Info -Event "sync.game.completed" -DiagnosticId $DiagnosticId -Game $Game -Details ([ordered]@{
        status = $result.status
        added = $added
        pages = $pages
        accounts = $accounts.Count
        unresolved = $unresolved
    })
    return [pscustomobject]@{
        Archive = $working
        Result = [pscustomobject]$result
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
    $fullScan = (Get-ObjectValue -Object $Body -Name "full" -Default $false) -eq $true
    $manualMode = -not [string]::IsNullOrWhiteSpace($url)
    $allGameAutomaticMode = (-not $manualMode) -and [string]::IsNullOrWhiteSpace($requestedGame)

    Write-RunLog -Level Info -Event "sync.started" -DiagnosticId $DiagnosticId -Details ([ordered]@{
        mode = if ($manualMode) { "manual" } elseif ($allGameAutomaticMode) { "automatic_all" } else { "automatic_one" }
        requestedGame = if ([string]::IsNullOrWhiteSpace($requestedGame)) { "all" } else { $requestedGame }
        fullScan = $fullScan
    })

    $candidatesByGame = @{}
    $resultByGame = @{}
    if ($manualMode) {
        $captured = Resolve-CapturedGachaUrl -Url $url -RequestedGame $requestedGame
        $games = @([string]$captured.Game)
        $candidatesByGame[$games[0]] = @([pscustomobject]@{
            Captured = $captured
            ObservedAt = [DateTime]::UtcNow
            TimeKnown = $false
            SourceKind = "manual"
            FileRole = ""
        })
    } else {
        $games = if ($allGameAutomaticMode) { @("hk4e", "hkrpg", "nap") } else { @($requestedGame) }
        $scanFailed = $false
        $gameSeen = $false
        foreach ($game in $games) {
            Send-SyncProgress -Details ([ordered]@{ phase = "discover"; game = $game })
            try {
                $discovery = Find-GachaUrlCandidates -Game $game -DiagnosticId $DiagnosticId
            } catch {
                # A crash here used to look exactly like "no link found".
                $scanError = Get-PublicErrorInfo -ErrorRecord $_
                Write-InternalErrorLog -ErrorRecord $_ -Operation "discovery" -DiagnosticId $DiagnosticId -Game $game
                Write-RunLog -Level Warning -Event "sync.discovery.failed" -DiagnosticId $DiagnosticId -Game $game -Code $scanError.Code -Message $scanError.Message
                $scanFailed = $true
                $resultByGame[$game] = [pscustomobject][ordered]@{
                    game = $game
                    status = "scan_failed"
                    added = 0
                    pages = 0
                    error = [pscustomobject][ordered]@{ code = [string]$scanError.Code; message = [string]$scanError.Message }
                }
                continue
            }
            if ([bool]$discovery.GameSeen) { $gameSeen = $true }
            if (@($discovery.Candidates).Count -gt 0) {
                $candidatesByGame[$game] = @($discovery.Candidates)
            } else {
                $resultByGame[$game] = [pscustomobject][ordered]@{ game = $game; status = "not_found"; added = 0; pages = 0 }
            }
        }
        if ($candidatesByGame.Count -eq 0) { Throw-NoLinkFound -ScanFailed $scanFailed -GameSeen $gameSeen }
    }

    $working = $BaseArchive
    $succeeded = 0
    $firstFailure = $null
    foreach ($game in $games) {
        if (-not $candidatesByGame.ContainsKey($game)) { continue }
        try {
            $sync = Invoke-GameSync -Game $game -Candidates @($candidatesByGame[$game]) -BaseArchive $working -FullScan:$fullScan -DiagnosticId $DiagnosticId
            $working = $sync.Archive
            $succeeded++
            $resultByGame[$game] = $sync.Result
        } catch {
            $syncError = Get-PublicErrorInfo -ErrorRecord $_
            Write-InternalErrorLog -ErrorRecord $_ -Operation "sync_game" -DiagnosticId $DiagnosticId -Game $game
            Write-RunLog -Level Warning -Event "sync.game.failed" -DiagnosticId $DiagnosticId -Game $game -Code $syncError.Code -Message $syncError.Message
            if ((-not $allGameAutomaticMode) -or ($syncError.Code -eq "sync_cancelled")) { throw }
            if ($null -eq $firstFailure) { $firstFailure = $syncError }
            $resultByGame[$game] = [pscustomobject][ordered]@{
                game = $game
                status = "failed"
                added = 0
                pages = 0
                error = [pscustomobject][ordered]@{ code = [string]$syncError.Code; message = [string]$syncError.Message }
            }
        }
    }
    if (($succeeded -eq 0) -and ($null -ne $firstFailure)) {
        Throw-PublicError -Status ([int]$firstFailure.Status) -Code ([string]$firstFailure.Code) -Message ([string]$firstFailure.Message)
    }

    $results = @($games | Where-Object { $resultByGame.ContainsKey($_) } | ForEach-Object { $resultByGame[$_] })
    $script:LastSyncAt = [DateTime]::UtcNow
    Write-RunLog -Level Info -Event "sync.completed" -DiagnosticId $DiagnosticId -Details ([ordered]@{
        gamesSucceeded = $succeeded
        gamesReported = $results.Count
    })
    return [pscustomobject][ordered]@{
        Archive = $working
        Results = $results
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
            recovery = $script:ArchiveRecovery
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
        Test-RequestOrigin -Request $Context.Request
        $bytes = $script:Utf8NoBom.GetBytes((Get-ArchiveJson))
        Write-ResponseBytes -Context $Context -Status 200 -ContentType "application/json; charset=utf-8" -Bytes $bytes -NoStore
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
        $result = Import-ArchiveDocument -Document (Get-ImportDocument -Body $body) -DiagnosticId ([string]$Context.DiagnosticId)
        Write-JsonResponse -Context $Context -Value ([pscustomobject]$result)
        return
    }

    if (($Method -eq "POST") -and ($Path -eq "/api/import/previous")) {
        Test-RequestOrigin -Request $Context.Request
        $result = Import-PreviousArchives -DiagnosticId ([string]$Context.DiagnosticId)
        Write-JsonResponse -Context $Context -Value ([pscustomobject]$result)
        return
    }

    if (($Method -eq "POST") -and ($Path -eq "/api/sync")) {
        Test-RequestOrigin -Request $Context.Request
        Invoke-SyncRequest -Context $Context
        return
    }

    if (($Method -eq "POST") -and ($Path -eq "/api/link/copy")) {
        Test-RequestOrigin -Request $Context.Request
        $body = Read-RequestJson -Request $Context.Request -MaximumBytes $script:MaxSyncBodyBytes
        $game = [string](Get-ObjectValue -Object $body -Name "game" -Default "")
        if ($game -notin @("hk4e", "hkrpg", "nap")) {
            Throw-PublicError -Status 400 -Code "invalid_game" -Message "game 必須是 hk4e、hkrpg 或 nap。"
        }
        Write-JsonResponse -Context $Context -Value (Copy-GachaLink -Game $game -DiagnosticId ([string]$Context.DiagnosticId))
        return
    }

    if (($Method -eq "GET") -and ($Path -eq "/api/items")) {
        Test-RequestOrigin -Request $Context.Request
        $bytes = [IO.File]::ReadAllBytes((Get-ItemIndex).Path)
        Write-ResponseBytes -Context $Context -Status 200 -ContentType "application/json; charset=utf-8" -Bytes $bytes -NoStore
        return
    }

    if (($Method -eq "GET") -and ($Path -eq "/api/updates")) {
        Test-RequestOrigin -Request $Context.Request
        Write-JsonResponse -Context $Context -Value (Get-UpdateStatus)
        return
    }

    if (($Method -eq "POST") -and ($Path -eq "/api/updates/check")) {
        Test-RequestOrigin -Request $Context.Request
        Start-ReleaseCheck
        Write-JsonResponse -Context $Context -Value (Get-UpdateStatus)
        return
    }

    if (($Method -eq "POST") -and ($Path -eq "/api/updates/items")) {
        Test-RequestOrigin -Request $Context.Request
        Write-JsonResponse -Context $Context -Value (Update-ItemIndex -DiagnosticId ([string]$Context.DiagnosticId))
        return
    }

    if (($Method -eq "GET") -and ($Path -eq "/api/export/uigf")) {
        Test-RequestOrigin -Request $Context.Request
        $archive = Read-Archive
        $export = Get-ExportDocument -Archive $archive
        $bytes = $script:Utf8NoBom.GetBytes(($export | ConvertTo-Json -Depth 32))
        $fileName = "StarDustArchive-UIGF-v4.2-$([DateTime]::Now.ToString('yyyyMMdd-HHmmss')).json"
        Write-ResponseBytes -Context $Context -Status 200 -ContentType "application/json; charset=utf-8" -Bytes $bytes -FileName $fileName -NoStore
        return
    }

    if (($Method -eq "GET") -and ($Path -eq "/api/export/csv")) {
        Test-RequestOrigin -Request $Context.Request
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
        $image = [regex]::Match($path, '^/item-images/(hk4e|hkrpg|nap)/(\d{4,8})$')
        if ($image.Success) {
            Test-RequestOrigin -Request $Context.Request
            Write-ItemImage -Context $Context -Key "$($image.Groups[1].Value)|$($image.Groups[2].Value)"
            return
        }
        Write-StaticFile -Context $Context -Path $path
    } catch {
        Write-InternalErrorLog -ErrorRecord $_ -Operation "request" -DiagnosticId ([string]$Context.DiagnosticId)
        $info = Get-PublicErrorInfo -ErrorRecord $_
        if ([bool]$Context.ResponseSent) {
            # A second response head would corrupt the first one.
            Close-HttpContext -Context $Context
        } else {
            Write-ErrorResponse -Context $Context -Info $info
        }
    }
}

function Invoke-ClientConnection {
    param([Parameter(Mandatory = $true)][Net.Sockets.TcpClient]$Client)

    $stream = $null
    $context = $null
    try {
        $stream = $Client.GetStream()
        $context = Read-TcpHttpContext -Client $Client -Stream $stream
        Handle-Request -Context $context
    } catch {
        $info = Get-PublicErrorInfo -ErrorRecord $_
        if ($null -eq $context) {
            $context = [pscustomobject][ordered]@{
                Client = $Client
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

function Invoke-ServiceLoop {
    param([Parameter(Mandatory = $true)][Net.Sockets.TcpListener]$Listener)

    # Browsers open spare connections and leave them silent. Reading from one at
    # once would hold up every other request until it timed out, so a connection
    # is only served when it already has something to read.
    $waiting = New-Object System.Collections.ArrayList
    while ($script:Running) {
        $readable = New-Object System.Collections.ArrayList
        if ($waiting.Count -lt 48) { [void]$readable.Add($Listener.Server) }
        foreach ($entry in $waiting) { [void]$readable.Add($entry.Client.Client) }
        [Net.Sockets.Socket]::Select($readable, $null, $null, 1000000)

        if ($readable.Contains($Listener.Server)) {
            try {
                $client = $Listener.AcceptTcpClient()
                $client.NoDelay = $true
                $client.ReceiveTimeout = 15000
                $client.SendTimeout = 30000
                [void]$waiting.Add([pscustomobject]@{ Client = $client; AcceptedAt = [DateTime]::UtcNow })
            } catch {
                # The browser gave up first. That must not end the service.
                Write-InternalErrorLog -ErrorRecord $_ -Operation "accept"
            }
        }

        $stillWaiting = New-Object System.Collections.ArrayList
        foreach ($entry in $waiting) {
            if (-not $script:Running) {
                try { $entry.Client.Close() } catch { }
            } elseif ($readable.Contains($entry.Client.Client)) {
                $available = 0
                try { $available = $entry.Client.Available } catch { }
                if ($available -gt 0) {
                    Invoke-ClientConnection -Client $entry.Client
                } else {
                    try { $entry.Client.Close() } catch { }
                }
            } elseif (([DateTime]::UtcNow - $entry.AcceptedAt).TotalSeconds -gt 60) {
                try { $entry.Client.Close() } catch { }
            } else {
                [void]$stillWaiting.Add($entry)
            }
        }
        $waiting = $stillWaiting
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
        Throw-PublicError -Status 500 -Code "listen_failed" -Message "無法啟動 127.0.0.1:27183；請確認連接埠沒有被其他程式占用，再重新開啟。"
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
        Invoke-ServiceLoop -Listener $listener
    } finally {
        $listener.Stop()
        Write-RunLog -Level Info -Event "service.stopped"
    }
}

try {
    Start-StarDustArchiveService
} catch {
    $public = Get-PublicErrorInfo -ErrorRecord $_
    Write-InternalErrorLog -ErrorRecord $_ -Operation "start"
    Write-RunLog -Level Error -Event "service.crashed" -Code $public.Code -Message $public.Message
    # The desktop window shows this line, so it must be the plain message.
    try { [Console]::OutputEncoding = $script:Utf8NoBom } catch { }
    [Console]::Error.WriteLine($public.Message)
    exit 1
}
