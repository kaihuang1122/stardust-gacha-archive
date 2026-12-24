#requires -Version 5.1

[CmdletBinding()]
param()

# PowerShell finds a misspelled function or parameter name only when that line
# runs, which for error handling may be never before a release.

$ErrorActionPreference = "Stop"
$path = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\local\StarDustArchive.ps1"))
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw "Parse error: $($parseErrors[0].Message)" }

$problems = New-Object System.Collections.ArrayList
$parameters = @{}
foreach ($function in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    if ($parameters.ContainsKey($function.Name)) { [void]$problems.Add("$($function.Name) is defined twice") }
    $block = if ($null -ne $function.Body.ParamBlock) { $function.Body.ParamBlock.Parameters } else { $function.Parameters }
    $parameters[$function.Name] = @($block | Where-Object { $null -ne $_ } | ForEach-Object { $_.Name.VariablePath.UserPath })
}

$called = @{}
foreach ($command in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true)) {
    $name = $command.GetCommandName()
    if ([string]::IsNullOrEmpty($name)) { continue }
    $called[$name] = $true
    $line = $command.Extent.StartLineNumber
    if (-not $parameters.ContainsKey($name)) {
        if ($null -eq (Get-Command $name -ErrorAction SilentlyContinue)) { [void]$problems.Add("line ${line}: unknown command $name") }
        continue
    }
    foreach ($element in $command.CommandElements) {
        if ($element -isnot [Management.Automation.Language.CommandParameterAst]) { continue }
        $matching = @($parameters[$name] + @("ErrorAction") | Where-Object { $_ -like "$($element.ParameterName)*" })
        if ($matching.Count -eq 0) { [void]$problems.Add("line ${line}: $name has no parameter $($element.ParameterName)") }
    }
}
foreach ($name in $parameters.Keys) {
    if (-not $called.ContainsKey($name)) { [void]$problems.Add("$name is never called") }
}
if ($problems.Count -gt 0) { throw ($problems -join "; ") }

Write-Output "service static regression: $($parameters.Count) functions, every call and parameter name passed"
