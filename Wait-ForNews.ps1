<#
.SYNOPSIS
Waits until Builder has news, prints it, and stops.

.DESCRIPTION
For an assistant that looks after the cards. Looking every half hour costs tokens each time, also when nothing
happened. This script waits without an AI call. Start it in the background: the assistant is called when it stops.

News is: a card was merged or is ready, a card failed, no card is waiting, the usage limit was reached, or
nothing moved for a long time, or Builder is busy but merges nothing. Every piece of news is told once. The file runs\news-told.txt remembers that.
It only reads files on this PC. It never asks GitHub and changes nothing else.

.EXAMPLE
pwsh -File Wait-ForNews.ps1 -DataFolder C:\code\builder-data -LogFile C:\code\builder-data\last-start.log
#>
param(
    # The folder with the folder "runs": the same as for run.ps1.
    [string]$DataFolder = $PSScriptRoot,
    # The file to which your Windows task writes the output of run.ps1. Without it an empty queue looks like standing still.
    [string]$LogFile,
    # No file of the newest run and no line in the log changed for this long: the queue stands still.
    [ValidateRange(1, 1440)] [int]$StillMinutes = 45,
    # No card was merged for this long, although Builder is busy. Told again after each further period. 0 means never.
    [ValidateRange(0, 10080)] [int]$NoMergeMinutes = 120,
    [ValidateRange(1, 600)] [int]$EverySeconds = 30,
    # Stop without news after this long. 0 means: wait until there is news.
    [ValidateRange(0, 10080)] [int]$MaxMinutes = 0
)

$ErrorActionPreference = 'Stop'
$runs = Join-Path $DataFolder 'runs'
if (-not (Test-Path -LiteralPath $runs -PathType Container)) { throw "There is no folder $runs." }
$toldPath = Join-Path $runs 'news-told.txt'
$started = Get-Date

function Get-RunFolders { @(Get-ChildItem -LiteralPath $runs -Directory | Where-Object Name -match '^\d{8}-\d{6}-' | Sort-Object Name) }

# One line of news about a run that ended, or nothing.
function Get-RunNews {
    param([System.IO.DirectoryInfo]$Run)

    $path = Join-Path $Run.FullName 'final.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
    # Builder may be writing the file at this moment. The next look reads it again.
    try { $final = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } catch { return }
    if (-not $final) { return }
    # A draft is not a result. The run that tests it brings the news.
    if ($final.status -eq 'draft') { return }
    # "passed" becomes "merged" a moment later when Builder merges by itself.
    if ($final.status -eq 'passed' -and (Get-Item -LiteralPath $path).LastWriteTime -gt (Get-Date).AddMinutes(-10)) { return }
    $detail = switch ($final.status) {
        'error' { ([string]$final.error -split "`r?`n")[0] }
        'blocked' { [string]$final.review.summary }
        default { [string]$final.pullRequest }
    }
    "Card #$($final.issue) $($final.status): $detail ($($Run.Name))"
}

# Why the queue does not move, or nothing. The first word does not change while the reason stays the same.
function Get-StillNews {
    param([System.IO.DirectoryInfo]$Newest)

    $times = @($started.AddMinutes(-$StillMinutes))
    $finished = -not $Newest -or (Test-Path -LiteralPath (Join-Path $Newest.FullName 'final.json') -PathType Leaf)
    if ($Newest) { $times += @(Get-ChildItem -LiteralPath $Newest.FullName -Recurse -File | ForEach-Object LastWriteTime) }
    if ($LogFile -and (Test-Path -LiteralPath $LogFile -PathType Leaf)) {
        $times += (Get-Item -LiteralPath $LogFile).LastWriteTime
        $last = [string](Get-Content -LiteralPath $LogFile -Tail 1)
        if ($finished -and $last -match 'No approved actionable issue is waiting') { return 'EMPTY No approved card is ready.' }
        if ($last -match 'usage limit was reached') { return "LIMIT $last" }
    }
    $lastChange = ($times | Measure-Object -Maximum).Maximum
    if ($lastChange -le (Get-Date).AddMinutes(-$StillMinutes)) { return "STILL Nothing changed for $StillMinutes minutes." }
}

# The first start: what ended before is not news.
if (-not (Test-Path -LiteralPath $toldPath)) {
    @(Get-RunFolders | Where-Object { Get-RunNews $_ } | ForEach-Object Name) | Set-Content -LiteralPath $toldPath
}

while ($true) {
    $told = @(Get-Content -LiteralPath $toldPath)
    $folders = Get-RunFolders
    $news = @(); $keys = @()
    foreach ($run in $folders | Where-Object Name -notin $told) {
        $line = Get-RunNews $run
        if ($line) { $news += $line; $keys += $run.Name }
    }
    $newest = $folders | Select-Object -Last 1
    $still = Get-StillNews $newest
    if ($still) {
        # The same standstill is told once. It is news again after the next run.
        $key = "$(($still -split ' ')[0]) after $($newest.Name)"
        if ($key -notin $told) { $news += ($still -split ' ', 2)[1]; $keys += $key }
    }
    if ($NoMergeMinutes -gt 0) {
        # From the last merge, or from the first run when there was none.
        $mergedAt = $null
        foreach ($run in $folders | Sort-Object Name -Descending) {
            $path = Join-Path $run.FullName 'final.json'
            if ((Test-Path -LiteralPath $path -PathType Leaf) -and (Get-Content -LiteralPath $path -Raw) -match '"status":\s*"merged"') {
                $mergedAt = @{ Name = $run.Name; Time = (Get-Item -LiteralPath $path).LastWriteTime }; break
            }
        }
        if (-not $mergedAt -and $folders.Count) { $mergedAt = @{ Name = 'the start'; Time = $folders[0].CreationTime } }
        if ($mergedAt) {
            $minutes = [int][math]::Floor(((Get-Date) - $mergedAt.Time).TotalMinutes)
            $periods = [math]::Floor($minutes / $NoMergeMinutes)
            $key = "NOMERGE $periods after $($mergedAt.Name)"
            if ($periods -ge 1 -and $key -notin $told) { $news += "No card was merged for $minutes minutes. Look at the newest run: $($newest.Name)"; $keys += $key }
        }
    }
    if ($news.Count -gt 0) {
        Add-Content -LiteralPath $toldPath -Value $keys
        $news
        return
    }
    if ($MaxMinutes -gt 0 -and (Get-Date) -gt $started.AddMinutes($MaxMinutes)) { 'No news.'; return }
    Start-Sleep -Seconds $EverySeconds
}
