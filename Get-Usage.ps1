<#
.SYNOPSIS
Shows how many tokens the runs of Builder and the assistant used, per day.

.DESCRIPTION
Builder's own calls come from the folder with the runs. The assistant, which writes the cards
and gives hints, comes from the session files that Claude Code keeps on this
computer. Nothing is sent anywhere.

"New" is text that the model read for the first time, "again" is text it had read before. Text
that is read again is much cheaper. "Written" is what the model wrote, its thinking included.

.PARAMETER DataFolder
The folder with "runs" in it: the one you give to run.ps1. Without it, Builder's own folder.

.PARAMETER Sessions
Which session folders of Claude Code count, such as '*my-app*'. Empty: no assistant.

.PARAMETER Days
How many days back.

.EXAMPLE
pwsh -File Get-Usage.ps1 -DataFolder C:\code\builder-data -Sessions '*my-app*'
#>
param(
    [string] $DataFolder = $PSScriptRoot,
    [string] $Sessions = '',
    [int] $Days = 7,
    [string] $SessionRoot = (Join-Path $HOME '.claude\projects')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$since = [datetime]::Today.AddDays(1 - $Days)
$totals = @{}

# Adds one call to the total of its day and role.
function Add-Call {
    param([datetime] $Day, [string] $Who, [string] $Model, [long] $New, [long] $Again, [long] $Written)
    $key = '{0:yyyy-MM-dd}|{1}|{2}' -f $Day, $Who, $Model
    if (-not $totals.ContainsKey($key)) { $totals[$key] = @{ Calls = 0; New = 0L; Again = 0L; Written = 0L } }
    $total = $totals[$key]
    $total.Calls++; $total.New += $New; $total.Again += $Again; $total.Written += $Written
}

# Reads a number from JSON text. The newest value counts when it appears more than once.
function Get-Number([string] $Text, [string] $Name) {
    $found = [regex]::Matches($Text, "`"$Name`":(\d+)")
    return $(if ($found.Count) { [long]$found[$found.Count - 1].Groups[1].Value } else { 0L })
}

$runs = Join-Path $DataFolder 'runs'
$files = @(if (Test-Path -LiteralPath $runs) { Get-ChildItem -LiteralPath $runs -Recurse -File -Filter '*.stdout.jsonl' | Where-Object LastWriteTime -ge $since })
foreach ($file in $files) {
    $role = $file.Name -replace '-.*$', ''
    if ($file.Name -eq 'reviewer-claude.stdout.jsonl') {
        $line = @([System.IO.File]::ReadLines($file.FullName) | Where-Object { $_ -match '"type":\s*"result"' }) | Select-Object -Last 1
        if (-not $line) { continue }
        $answer = $line | ConvertFrom-Json
        $usage = $answer.usage
        $model = @($answer.modelUsage.PSObject.Properties.Name)[0]
        Add-Call -Day $file.LastWriteTime -Who $role -Model $model -New ($usage.input_tokens + $usage.cache_creation_input_tokens) -Again $usage.cache_read_input_tokens -Written $usage.output_tokens
    } else {
        $line = @([System.IO.File]::ReadLines($file.FullName) | Where-Object { $_ -match '"type":"turn\.completed"' }) | Select-Object -Last 1
        if (-not $line) { continue }
        $record = Join-Path $file.DirectoryName $(if ($role -eq 'reviewer') { 'reviewer-run.json' } else { 'implementation.json' })
        $model = if (Test-Path -LiteralPath $record) { [string](Get-Content -Raw -LiteralPath $record | ConvertFrom-Json).model } else { 'unknown' }
        $again = Get-Number $line 'cached_input_tokens'
        Add-Call -Day $file.LastWriteTime -Who $role -Model $model -New ((Get-Number $line 'input_tokens') - $again) -Again $again -Written (Get-Number $line 'output_tokens')
    }
}

if ($Sessions -and (Test-Path -LiteralPath $SessionRoot)) {
    # One answer takes several lines with the same id. Only the last one has the final numbers.
    $answers = @{}
    $files = Get-ChildItem -Path (Join-Path $SessionRoot $Sessions) -Directory | Get-ChildItem -Recurse -File -Filter '*.jsonl' | Where-Object LastWriteTime -ge $since
    foreach ($file in $files) {
        foreach ($line in [System.IO.File]::ReadLines($file.FullName)) {
            if (-not $line.Contains('"type":"assistant"')) { continue }
            $entry = $line | ConvertFrom-Json
            if ($entry.type -ne 'assistant' -or $entry.message.model -notlike 'claude-*') { continue }
            $answers[[string]$entry.message.id] = @{ Day = ([datetime]$entry.timestamp).ToLocalTime(); Model = $entry.message.model; Usage = $entry.message.usage }
        }
    }
    foreach ($answer in $answers.Values | Where-Object { $_.Day -ge $since }) {
        $usage = $answer.Usage
        Add-Call -Day $answer.Day -Who 'assistant' -Model $answer.Model -New ($usage.input_tokens + $usage.cache_creation_input_tokens) -Again $usage.cache_read_input_tokens -Written $usage.output_tokens
    }
}

$totals.Keys | Sort-Object | ForEach-Object {
    $day, $who, $model = $_ -split '\|'
    [pscustomobject]@{ Day = $day; Who = $who; Model = $model; Calls = $totals[$_].Calls; New = '{0:N0}' -f $totals[$_].New; Again = '{0:N0}' -f $totals[$_].Again; Written = '{0:N0}' -f $totals[$_].Written }
} | Format-Table -AutoSize | Out-String -Width 160 | Write-Output
