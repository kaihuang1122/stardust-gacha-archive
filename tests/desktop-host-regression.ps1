#requires -Version 5.1

[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

function Assert-True {
    param(
        [bool]$Condition,
        [string]$Message
    )

    if (-not $Condition) { throw $Message }
}

function Assert-Match {
    param(
        [string]$Text,
        [string]$Pattern,
        [string]$Message
    )

    $options = [Text.RegularExpressions.RegexOptions]::IgnoreCase -bor
        [Text.RegularExpressions.RegexOptions]::Singleline
    if (-not [regex]::IsMatch($Text, $Pattern, $options)) { throw $Message }
}

function Read-RequiredText {
    param(
        [string]$Path,
        [string]$Label
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Missing desktop host $Label`: $Path"
    }
    return [IO.File]::ReadAllText($Path)
}

$projectRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
$desktopRoot = Join-Path $projectRoot "desktop"
$programPath = Join-Path $desktopRoot "Program.cs"
$mainFormPath = Join-Path $desktopRoot "MainForm.cs"
$processJobPath = Join-Path $desktopRoot "ProcessJob.cs"
$manifestPath = Join-Path $desktopRoot "app.manifest"
$buildPath = Join-Path $desktopRoot "build.ps1"

$program = Read-RequiredText -Path $programPath -Label "entry source"
$mainForm = Read-RequiredText -Path $mainFormPath -Label "window source"
$processJob = Read-RequiredText -Path $processJobPath -Label "owned-process source"
[void](Read-RequiredText -Path $manifestPath -Label "application manifest")
$build = Read-RequiredText -Path $buildPath -Label "build script"
$hostSource = "$program`n$mainForm`n$processJob"

# A second launch must not create another service/window.  The ownership result
# from the named mutex must participate in the decision to open MainForm.
Assert-Match $program '\bMutex\s*\(' "Desktop host does not create a named single-instance mutex."
Assert-Match $program '\b(createdNew|created|ownsMutex|isFirstInstance)\b' "Desktop host does not retain the mutex ownership result."
Assert-Match $program '(createdNew|created|ownsMutex|isFirstInstance)[\s\S]{0,500}(MainForm|Application\.Run)|(?:MainForm|Application\.Run)[\s\S]{0,500}(createdNew|created|ownsMutex|isFirstInstance)' "Desktop host startup is not gated by the single-instance result."

# The embedded host owns browser presentation, so the PowerShell service must
# never open a second browser window.
Assert-Match $mainForm '(ArgumentList|Arguments)[\s\S]{0,500}-NoBrowser|-NoBrowser[\s\S]{0,500}(ArgumentList|Arguments)' "PowerShell service is not started with -NoBrowser."

# Only the exact local HTTP origin may remain inside WebView2.  Other
# navigations and new windows must be cancelled and delegated to Windows.
Assert-Match $mainForm 'http://127\.0\.0\.1:27183/?' "Desktop host does not use the fixed loopback service origin."
Assert-Match $mainForm 'NavigationStarting' "Desktop host does not validate top-level WebView2 navigation."
Assert-Match $mainForm '(Host|DnsSafeHost)[\s\S]{0,300}127\.0\.0\.1|127\.0\.0\.1[\s\S]{0,300}(Host|DnsSafeHost)' "WebView2 navigation does not enforce the 127.0.0.1 host allowlist."
Assert-Match $mainForm '(Scheme|UriSchemeHttp)[\s\S]{0,300}(http|UriSchemeHttp)|(http|UriSchemeHttp)[\s\S]{0,300}(Scheme|UriSchemeHttp)' "WebView2 navigation does not enforce the HTTP scheme."
Assert-Match $mainForm 'NewWindowRequested' "Desktop host does not intercept popup/external-link requests."
Assert-Match $mainForm 'NewWindowRequested[\s\S]{0,800}IsAllowedLocalUri[\s\S]{0,500}(Navigate|Source)' "Local new-window requests are not kept inside the desktop host."
Assert-Match $mainForm '(UseShellExecute\s*=\s*true|Process\.Start)[\s\S]{0,700}(Uri|url|Target|external)|(Uri|url|Target|external)[\s\S]{0,700}(UseShellExecute\s*=\s*true|Process\.Start)' "External links are not delegated to the system browser."

# A process merely occupying the loopback port must not be mistaken for this
# service.  Status is parsed and every identifying field is compared exactly.
Assert-Match $mainForm 'JavaScriptSerializer' "Service status is not parsed as JSON."
foreach ($field in @('ok', 'staticReady', 'service', 'serviceVersion', 'bind')) {
    Assert-Match $mainForm "status\.$field" "Service compatibility does not validate status.$field."
}
Assert-Match $mainForm 'httpClient\.Timeout\s*=\s*TimeSpan\.FromSeconds\((?:[3-9][0-9]|[1-9][0-9]{2,})\)' "Desktop startup handshake timeout is too short for a legacy archive migration."

# The React close command must cross the WebView boundary explicitly.  The
# host, rather than page JavaScript, remains responsible for process cleanup.
Assert-Match $mainForm 'WebMessageReceived' "Desktop host does not listen for WebView2 close messages."
Assert-Match $mainForm 'WebViewMessageReceived[\s\S]{0,700}(e\.Source|Source)' "Desktop close messages are not restricted to the local document source."
Assert-Match $mainForm 'message\.Count\s*==\s*1' "Desktop close messages are not validated as an exact payload."
Assert-Match $mainForm '(TryGetWebMessageAsString|WebMessageAsJson)[\s\S]{0,500}["'']close(?:-app)?["'']|["'']close(?:-app)?["''][\s\S]{0,500}(TryGetWebMessageAsString|WebMessageAsJson)' "Desktop host does not recognize the WebMessage close command."
Assert-Match $mainForm 'WebMessageReceived[\s\S]{0,1200}(Close\s*\(|BeginInvoke|Invoke)' "WebMessage close does not close the host window."

# The shutdown endpoint rejects requests without the exact local Origin.
Assert-Match $mainForm '/api/shutdown' "Desktop host does not call the service shutdown endpoint."
Assert-Match $mainForm '(POST|PostAsync|HttpMethod\.Post)' "Desktop host shutdown is not an HTTP POST."
Assert-Match $mainForm '(Origin|Headers)[\s\S]{0,500}http://127\.0\.0\.1:27183|http://127\.0\.0\.1:27183[\s\S]{0,500}(Origin|Headers)' "Desktop host shutdown request does not send the exact loopback Origin header."
Assert-Match $mainForm 'serviceAttached[\s\S]{0,900}(Post|SendAsync)' "An attached compatible service is not included in graceful shutdown."

# Cleanup may terminate only the Process object created by this host.  Broad
# process-name enumeration or shell kill commands could stop unrelated apps.
$ignoreCase = [Text.RegularExpressions.RegexOptions]::IgnoreCase
Assert-True (-not [regex]::IsMatch("$mainForm`n$processJob", 'GetProcessesByName|Process\.GetProcesses\s*\(|\btaskkill\b|\bStop-Process\b', $ignoreCase)) "Desktop host contains a broad process-kill path."

# The entry point looks up another copy by name only to tell the user about it.
Assert-True (-not [regex]::IsMatch($program, '\.Kill\s*\(|CloseMainWindow|\.Close\s*\(|\btaskkill\b|\bStop-Process\b', $ignoreCase)) "The entry point can end another copy."
Assert-Match $program 'GetProcessesByName[\s\S]{0,600}ExecutablePath|ExecutablePath[\s\S]{0,600}GetProcessesByName' "A second copy in another folder is not announced."
Assert-Match $mainForm '(serviceProcess|ownedProcess|childProcess)[\s\S]{0,1000}\.Kill\s*\(|\.Kill\s*\([\s\S]{0,1000}(serviceProcess|ownedProcess|childProcess)' "Desktop host does not limit forced termination to its owned service Process object."
Assert-Match $processJob '(AssignProcess|AddProcess|ProcessHandle|SafeHandle|\.Handle)' "ProcessJob does not attach the owned child process to its job object."

# WebView2 browser state must live in per-user AppData, not beside the portable
# executable where it could corrupt or lock the release payload.
Assert-Match $mainForm 'LocalApplicationData' "WebView2 user data is not rooted in Local AppData."
Assert-Match $mainForm '(CreateAsync|CreationProperties|UserDataFolder)[\s\S]{0,800}(userData|webView|LocalApplicationData)|(userData|webView|LocalApplicationData)[\s\S]{0,800}(CreateAsync|CreationProperties|UserDataFolder)' "The AppData path is not passed to the WebView2 environment."
Assert-Match $mainForm 'CoreWebView2\s*!=\s*null\)\s*return' "Retry is not idempotent for an already initialized WebView2 control."
Assert-Match $mainForm 'BrowserProcessExited[\s\S]{0,900}ResetWebViewControl' "A failed WebView2 browser process is not replaced before retry."

Assert-Match $build 'SecurityProtocolType\]::Tls12' "PowerShell 5.1 package download does not enable TLS 1.2."
Assert-Match $build '/langversion:5' "Desktop compilation is not pinned to the supported C# language version."

$binRoot = Join-Path $desktopRoot "bin"
$appExeName = ((0x661F, 0x5875, 0x6A94, 0x6848 | ForEach-Object { [char]$_ }) -join "") + ".exe"
$requiredArtifacts = @(
    $appExeName,
    "Microsoft.Web.WebView2.Core.dll",
    "Microsoft.Web.WebView2.WinForms.dll",
    "WebView2Loader.dll",
    "local\StarDustArchive.ps1",
    "release\app\index.html"
)
$missingArtifacts = @($requiredArtifacts | Where-Object {
    -not (Test-Path -LiteralPath (Join-Path $binRoot $_) -PathType Leaf)
})
if ($missingArtifacts.Count -gt 0) {
    throw "Desktop host is not built or is incomplete. Run desktop\build.ps1 first. Missing from desktop\bin: $($missingArtifacts -join ', ')"
}

foreach ($artifact in $requiredArtifacts) {
    $item = Get-Item -LiteralPath (Join-Path $binRoot $artifact)
    Assert-True ($item.Length -gt 0) "Desktop host artifact is empty: $($item.FullName)"
}

# Closing the window during a retry once left it open for good: two stops used
# the same process handle, and the error skipped the final Close().
Assert-Match $mainForm 'if\s*\(serviceStop == null \|\| serviceStop\.IsCompleted\)\s*serviceStop\s*=\s*StopServiceOnceAsync\(\);' "Two stops of the service can overlap."
Assert-Match $mainForm 'await StopServiceAsync\(\);\s*\}\s*catch\s*\{[^{}]*\}\s*shutdownComplete = true;\s*Close\(\);' "An error while stopping can keep the window open."
Assert-Match $mainForm 'await StopServiceAsync\(\);\s*primaryButton\.Enabled = true;[^;]*if \(shutdownInProgress\) return;' "A retry can start the service in a closing window."
Assert-Match $mainForm 'if \(serviceAttached && IsServicePortListening\(\)\)' "Stopping waits for a service that is already gone."

Write-Output "desktop host regression: single instance, strict service identity, hidden startup, safe navigation/messages, retry recovery, attached-service shutdown, owned-child fallback, AppData isolation, and runnable payload passed"
