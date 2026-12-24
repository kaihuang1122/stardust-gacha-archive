#requires -Version 5.1

[CmdletBinding()]
param(
    [string]$Version = ""
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

function Join-Chars {
    param([int[]]$CodePoints)
    return (($CodePoints | ForEach-Object { [char]$_ }) -join "")
}

function Reset-StagingDirectory {
    param(
        [string]$Path,
        [string]$AllowedRoot
    )

    $resolvedPath = [IO.Path]::GetFullPath($Path)
    $resolvedRoot = [IO.Path]::GetFullPath($AllowedRoot).TrimEnd([IO.Path]::DirectorySeparatorChar)
    if (-not $resolvedPath.StartsWith($resolvedRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to reset a staging path outside the work directory: $resolvedPath"
    }
    if (Test-Path -LiteralPath $resolvedPath) {
        Remove-Item -LiteralPath $resolvedPath -Recurse -Force
    }
    New-Item -ItemType Directory -Path $resolvedPath -Force | Out-Null
}

$projectRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
$packageJson = Get-Content -LiteralPath (Join-Path $projectRoot "package.json") -Raw | ConvertFrom-Json
if ([string]::IsNullOrWhiteSpace($Version)) { $Version = [string]$packageJson.version }
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "Invalid release version: $Version" }

$appName = Join-Chars @(0x661F, 0x5875, 0x6A94, 0x6848)
$sourceLabel = Join-Chars @(0x539F, 0x59CB, 0x78BC)
$startName = (Join-Chars @(0x555F, 0x52D5)) + $appName + ".cmd"
$stopName = (Join-Chars @(0x505C, 0x6B62)) + $appName + ".cmd"
$exeName = $appName + ".exe"

$workRoot = Join-Path $projectRoot "work"
$outputRoot = Join-Path $projectRoot "outputs"
New-Item -ItemType Directory -Path $workRoot, $outputRoot -Force | Out-Null

$windowsStage = Join-Path $workRoot ("package-windows-v" + $Version + "-final")
$sourceStage = Join-Path $workRoot ("package-source-v" + $Version + "-final")
Reset-StagingDirectory -Path $windowsStage -AllowedRoot $workRoot
Reset-StagingDirectory -Path $sourceStage -AllowedRoot $workRoot

$desktopBin = Join-Path $projectRoot "desktop\bin"
$requiredRuntime = @(
    $exeName,
    "Microsoft.Web.WebView2.Core.dll",
    "Microsoft.Web.WebView2.WinForms.dll",
    "WebView2Loader.dll",
    "WebView2-LICENSE.txt",
    "local\StarDustArchive.ps1",
    "local\metadata\item-index.json",
    "local\metadata\item-images.zip",
    "local\metadata\HoYo.Gacha-LICENSE-MIT.txt",
    "THIRD-PARTY-NOTICES.md",
    "release\app\index.html"
)
foreach ($relativePath in $requiredRuntime) {
    if (-not (Test-Path -LiteralPath (Join-Path $desktopBin $relativePath) -PathType Leaf)) {
        throw "Desktop build is incomplete: desktop\bin\$relativePath"
    }
}
if (Test-Path -LiteralPath (Join-Path $desktopBin "local\data")) {
    throw "Desktop build contains test data. Re-run desktop\build.ps1 before packaging."
}

$windowsRoot = Join-Path $windowsStage $appName
New-Item -ItemType Directory -Path $windowsRoot -Force | Out-Null
Copy-Item -Path (Join-Path $desktopBin "*") -Destination $windowsRoot -Recurse -Force
foreach ($rootFile in @("LICENSE", "README.md", "THIRD-PARTY-NOTICES.md", $startName, $stopName)) {
    Copy-Item -LiteralPath (Join-Path $projectRoot $rootFile) -Destination $windowsRoot -Force
}

$sourceRoot = Join-Path $sourceStage ($appName + "-" + $sourceLabel)
New-Item -ItemType Directory -Path $sourceRoot -Force | Out-Null
foreach ($directory in @(".github", "app", "build", "db", "drizzle", "examples", "public", "release", "standalone", "tests", "worker")) {
    $source = Join-Path $projectRoot $directory
    if (Test-Path -LiteralPath $source -PathType Container) {
        Copy-Item -LiteralPath $source -Destination $sourceRoot -Recurse -Force
    }
}

$desktopSource = Join-Path $sourceRoot "desktop"
New-Item -ItemType Directory -Path $desktopSource -Force | Out-Null
foreach ($file in @("app.manifest", "build.ps1", "icon.ico", "icon.png", "MainForm.cs", "ProcessJob.cs", "Program.cs")) {
    Copy-Item -LiteralPath (Join-Path $projectRoot ("desktop\" + $file)) -Destination $desktopSource -Force
}

$localSource = Join-Path $sourceRoot "local"
New-Item -ItemType Directory -Path $localSource -Force | Out-Null
foreach ($file in @("StarDustArchive.ps1", $startName)) {
    Copy-Item -LiteralPath (Join-Path $projectRoot ("local\" + $file)) -Destination $localSource -Force
}
Copy-Item -LiteralPath (Join-Path $projectRoot "local\metadata") -Destination $localSource -Recurse -Force

$openAiSource = Join-Path $sourceRoot ".openai"
New-Item -ItemType Directory -Path $openAiSource -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $projectRoot ".openai\hosting.json") -Destination $openAiSource -Force

$rootSourceFiles = @(
    ".gitattributes",
    ".gitignore",
    "drizzle.config.ts",
    "eslint.config.mjs",
    "LICENSE",
    "next.config.ts",
    "package-lock.json",
    "package.json",
    "pnpm-lock.yaml",
    "postcss.config.mjs",
    "README.md",
    "THIRD-PARTY-NOTICES.md",
    "tsconfig.json",
    "vite.config.ts",
    "vite.local.config.ts",
    $startName,
    $stopName
)
foreach ($file in $rootSourceFiles) {
    Copy-Item -LiteralPath (Join-Path $projectRoot $file) -Destination $sourceRoot -Force
}

# GitHub drops every Chinese character from the name of an attached file.
$windowsZip = Join-Path $outputRoot ("StarDustArchive-Windows-v" + $Version + ".zip")
$sourceZip = Join-Path $outputRoot ("StarDustArchive-source-v" + $Version + ".zip")
foreach ($zip in @($windowsZip, $sourceZip)) {
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
}
Compress-Archive -Path (Join-Path $windowsStage "*") -DestinationPath $windowsZip -CompressionLevel Optimal
Compress-Archive -Path (Join-Path $sourceStage "*") -DestinationPath $sourceZip -CompressionLevel Optimal

$hashLines = @($windowsZip, $sourceZip) | ForEach-Object {
    $item = Get-Item -LiteralPath $_
    $hash = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash *$($item.Name)"
}
$hashPath = Join-Path $outputRoot ("SHA256SUMS-v" + $Version + ".txt")
# LF line ends: sha256sum -c takes a carriage return for part of the file name.
[IO.File]::WriteAllText($hashPath, (($hashLines -join "`n") + "`n"), (New-Object Text.UTF8Encoding($false)))

Write-Host "Release packages created:" -ForegroundColor Green
Get-Item -LiteralPath $windowsZip, $sourceZip, $hashPath | Select-Object FullName, Length
