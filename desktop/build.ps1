#requires -Version 5.1

[CmdletBinding()]
param(
    [string]$WebView2PackageRoot = ""
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$desktopRoot = [IO.Path]::GetFullPath($PSScriptRoot)
$projectRoot = [IO.Path]::GetFullPath((Join-Path $desktopRoot ".."))
$packageVersion = "1.0.4078.44"
$packageName = "Microsoft.Web.WebView2.$packageVersion"
$packageUri = "https://www.nuget.org/api/v2/package/Microsoft.Web.WebView2/$packageVersion"

if ([string]::IsNullOrWhiteSpace($WebView2PackageRoot)) {
    $workspacePackage = Join-Path $projectRoot "work\dependencies\$packageName"
    $localPackage = Join-Path $desktopRoot "packages\$packageName"
    if (Test-Path -LiteralPath $workspacePackage -PathType Container) {
        $WebView2PackageRoot = $workspacePackage
    } elseif (Test-Path -LiteralPath $localPackage -PathType Container) {
        $WebView2PackageRoot = $localPackage
    } else {
        $packagesRoot = Join-Path $desktopRoot "packages"
        New-Item -ItemType Directory -Path $packagesRoot -Force | Out-Null
        $nupkgPath = Join-Path $packagesRoot "$packageName.nupkg"
        $zipPath = Join-Path $packagesRoot "$packageName.zip"
        Write-Host "Downloading Microsoft WebView2 SDK $packageVersion..."
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -UseBasicParsing -Uri $packageUri -OutFile $nupkgPath
        Copy-Item -LiteralPath $nupkgPath -Destination $zipPath -Force
        Expand-Archive -LiteralPath $zipPath -DestinationPath $localPackage -Force
        $WebView2PackageRoot = $localPackage
    }
}

$WebView2PackageRoot = [IO.Path]::GetFullPath($WebView2PackageRoot)
$managedRoot = Join-Path $WebView2PackageRoot "lib\net462"
$nativeRoot = Join-Path $WebView2PackageRoot "runtimes\win-x64\native"
$coreDll = Join-Path $managedRoot "Microsoft.Web.WebView2.Core.dll"
$winFormsDll = Join-Path $managedRoot "Microsoft.Web.WebView2.WinForms.dll"
$loaderDll = Join-Path $nativeRoot "WebView2Loader.dll"
$licensePath = Join-Path $WebView2PackageRoot "LICENSE.txt"
foreach ($required in @($coreDll, $winFormsDll, $loaderDll, $licensePath)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
        throw "Missing WebView2 SDK file: $required"
    }
}

$compiler = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path -LiteralPath $compiler -PathType Leaf)) {
    throw "The 64-bit .NET Framework C# compiler is required: $compiler"
}

$binRoot = Join-Path $desktopRoot "bin"
if (Test-Path -LiteralPath $binRoot -PathType Container) {
    $resolvedBin = [IO.Path]::GetFullPath($binRoot)
    if (-not $resolvedBin.StartsWith($desktopRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to clean an unexpected build path: $resolvedBin"
    }
    Remove-Item -LiteralPath $resolvedBin -Recurse -Force
}
New-Item -ItemType Directory -Path $binRoot -Force | Out-Null

$appExeName = ((0x661F, 0x5875, 0x6A94, 0x6848 | ForEach-Object { [char]$_ }) -join "") + ".exe"
$outputPath = Join-Path $binRoot $appExeName
$manifestPath = Join-Path $desktopRoot "app.manifest"
$iconPath = Join-Path $desktopRoot "icon.ico"
$serviceSource = Join-Path $projectRoot "local\StarDustArchive.ps1"
$metadataSource = Join-Path $projectRoot "local\metadata"
$localLauncherName = ((0x555F, 0x52D5, 0x661F, 0x5875, 0x6A94, 0x6848 | ForEach-Object { [char]$_ }) -join "") + ".cmd"
$localLauncherSource = Join-Path (Join-Path $projectRoot "local") $localLauncherName
$staticSource = Join-Path $projectRoot "release\app"
$thirdPartyNoticesSource = Join-Path $projectRoot "THIRD-PARTY-NOTICES.md"
$sources = @(
    (Join-Path $desktopRoot "Program.cs"),
    (Join-Path $desktopRoot "MainForm.cs"),
    (Join-Path $desktopRoot "ProcessJob.cs")
)

$arguments = @(
    "/nologo",
    "/langversion:5",
    "/target:winexe",
    "/platform:x64",
    "/optimize+",
    "/debug-",
    "/win32manifest:$manifestPath",
    "/win32icon:$iconPath",
    "/out:$outputPath",
    "/reference:System.dll",
    "/reference:System.Core.dll",
    "/reference:System.Drawing.dll",
    "/reference:System.Net.Http.dll",
    "/reference:System.Windows.Forms.dll",
    "/reference:System.Web.Extensions.dll",
    "/reference:$coreDll",
    "/reference:$winFormsDll"
) + $sources

& $compiler $arguments
if ($LASTEXITCODE -ne 0) {
    throw "Desktop host compilation failed with exit code $LASTEXITCODE."
}

Copy-Item -LiteralPath $coreDll, $winFormsDll, $loaderDll -Destination $binRoot -Force
Copy-Item -LiteralPath $licensePath -Destination (Join-Path $binRoot "WebView2-LICENSE.txt") -Force

foreach ($payloadSource in @($serviceSource, $metadataSource, $staticSource, $thirdPartyNoticesSource)) {
    if (-not (Test-Path -LiteralPath $payloadSource)) {
        throw "Missing desktop runtime payload: $payloadSource"
    }
}
$localOutput = Join-Path $binRoot "local"
$staticOutput = Join-Path $binRoot "release\app"
New-Item -ItemType Directory -Path $localOutput, $staticOutput -Force | Out-Null
Copy-Item -LiteralPath $serviceSource -Destination $localOutput -Force
Copy-Item -LiteralPath $metadataSource -Destination $localOutput -Recurse -Force
Copy-Item -LiteralPath $thirdPartyNoticesSource -Destination $binRoot -Force
if (Test-Path -LiteralPath $localLauncherSource -PathType Leaf) {
    Copy-Item -LiteralPath $localLauncherSource -Destination $localOutput -Force
}
Copy-Item -Path (Join-Path $staticSource "*") -Destination $staticOutput -Recurse -Force

$artifacts = @(
    $outputPath,
    (Join-Path $binRoot "Microsoft.Web.WebView2.Core.dll"),
    (Join-Path $binRoot "Microsoft.Web.WebView2.WinForms.dll"),
    (Join-Path $binRoot "WebView2Loader.dll"),
    (Join-Path $localOutput "StarDustArchive.ps1"),
    (Join-Path $localOutput "metadata\genshin-item-map.json"),
    (Join-Path $localOutput "metadata\item-details.json"),
    (Join-Path $localOutput "metadata\HoYo.Gacha-LICENSE-MIT.txt"),
    (Join-Path $binRoot "THIRD-PARTY-NOTICES.md"),
    (Join-Path $staticOutput "index.html")
)
foreach ($artifact in $artifacts) {
    if (-not (Test-Path -LiteralPath $artifact -PathType Leaf)) {
        throw "Desktop build artifact is missing: $artifact"
    }
}

Write-Host "Desktop host built: $outputPath" -ForegroundColor Green
Get-Item -LiteralPath $artifacts | Select-Object Name, Length
