<#
.SYNOPSIS
Turns approved cards on a GitHub board into tested pull requests.

.DESCRIPTION
For each card, Builder makes a private copy of your project (a Git worktree), lets an AI
model write the code, runs your own checks, and asks a second AI call to review the result.
Only work that passes both becomes a pull request.

The way through this file, for one card:
  Invoke-QueueWorker    picks the next card and claims it
  Invoke-Run            does everything for that card, by calling:
    New-Worktree          makes the private copy
    Invoke-Gates          runs your checks, first without any change
    Invoke-Codex          calls the model, as implementer or as reviewer
    Invoke-ClaudeReviewer lets a Claude model review instead, when you set model.reviewer
    Test-ReviewDecision   decides whether the work is good enough
    New-PullRequest       commits, pushes and opens the pull request
    Set-RetryOrBlocked    decides what happens to a card that failed

Everything that happens in a run is written to its own folder in "runs". The next attempt
reads those files again, so Builder needs no database.

docs/HOW-IT-WORKS.md shows the same in a diagram. docs/SETTINGS.md lists all settings.

.PARAMETER ProjectRoot
The copy of your project that Builder starts from. It needs a .builder/config.json.

.PARAMETER DataFolder
A folder of your own for the runs, the private copies and builder-settings.json.

.PARAMETER Once
Does a few waiting cards and stops. Without it, Builder keeps watching the board.

.PARAMETER CheckOnly
Checks the setup and stops. Takes no card.

.PARAMETER AutoMerge
Merges work that passed the checks and the review, and tries failed cards again.

.PARAMETER ReleasePlanned
When nothing is approved, approves the next card from the backlog whose prerequisites are done.

.EXAMPLE
pwsh -File run.ps1 -ProjectRoot C:\code\my-app -CheckOnly

.EXAMPLE
pwsh -File run.ps1 -ProjectRoot C:\code\my-app -DataFolder C:\code\my-app-cards -Once
#>
[CmdletBinding()]
param(
    [string] $ProjectRoot = (Get-Location).Path,
    # Where runs, private copies and your own settings are kept. Without it: this folder.
    [string] $DataFolder = '',
    [switch] $Once,
    [switch] $CheckOnly,
    [switch] $AutoMerge,
    [switch] $ReleasePlanned,
    # Builder starts itself with these two, to write the next card while it tests this one.
    [int] $DraftCard = 0,
    [string] $DraftBase = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The orchestrator is Builder itself, the repository is the project it works on.
$orchestratorRoot = (Resolve-Path -LiteralPath $PSScriptRoot).Path
$repositoryRoot = (Resolve-Path -LiteralPath $ProjectRoot).Path
$settingsPath = Join-Path $orchestratorRoot 'config\settings.json'
$projectConfigPath = Join-Path $repositoryRoot '.builder\config.json'

# ------------------------------------------------------------------------------
# Small helpers
# ------------------------------------------------------------------------------

# Reads a property that may be missing. In strict mode, reading a missing property is an error.
function Get-OptionalProperty {
    param(
        [AllowNull()] $Object,
        [Parameter(Mandatory)] [string] $Name,
        $Default = $null
    )

    if ($null -ne $Object -and $null -ne $Object.PSObject.Properties[$Name]) {
        return $Object.PSObject.Properties[$Name].Value
    }
    return $Default
}

# Makes a full path from a path in the settings. A relative one starts at BasePath.
function Resolve-ConfiguredPath {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $BasePath
    )

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }
    return [System.IO.Path]::GetFullPath((Join-Path $BasePath $Path))
}

# Reads a JSON file and names the file when it is missing.
function Read-JsonFile {
    param([Parameter(Mandatory)] [string] $Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "JSON file was not found: $Path"
    }
    return Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json
}

# Writes a value as JSON. Makes the folder when it is not there yet.
function Write-JsonFile {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] $Value
    )

    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    $Value | ConvertTo-Json -Depth 80 | Set-Content -LiteralPath $Path -Encoding utf8
}

# Writes text as UTF-8. Makes the folder when it is not there yet.
function Write-TextFile {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [AllowEmptyString()] [string] $Content
    )

    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    $Content | Set-Content -LiteralPath $Path -Encoding utf8
}

# The fingerprint of a file. A run records it, to show later which rules were used.
function Get-Sha256 {
    param([Parameter(Mandatory)] [string] $Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# The beginning of a long text. Used where the beginning says most.
function Get-ShortText {
    param(
        [AllowEmptyString()] [string] $Text,
        [int] $MaxChars = 12000
    )

    if ($null -eq $Text) { return '' }
    if ($Text.Length -le $MaxChars) { return $Text }
    return $Text.Substring(0, $MaxChars) + "`n...[truncated]..."
}

# Windows starts only .exe files by their bare name. A tool that npm installed is a script.
function Resolve-Tool {
    param([Parameter(Mandatory)] [string] $Name)

    $found = @(Get-Command $Name -All -ErrorAction SilentlyContinue | Where-Object { $_.CommandType -in @('Application', 'ExternalScript') })
    if (@($found | Where-Object { $_.Source -like '*.exe' }).Count -gt 0) { return @($Name) }
    $script = $found | Where-Object { $_.Source -like '*.ps1' } | Select-Object -First 1
    if ($null -ne $script) { return @('pwsh', '-NoProfile', '-File', $script.Source) }
    return @($Name)
}

# Runs a program and returns its exit code and output. Every outside program goes through
# here: git, gh, codex and your checks. A program that takes too long is stopped, together
# with the programs that it started.
function Invoke-ProcessCapture {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [Parameter(Mandatory)] [AllowEmptyString()] [string[]] $Arguments,
        [Parameter(Mandatory)] [string] $WorkingDirectory,
        [AllowNull()] [string] $InputText,
        [int] $TimeoutSeconds = 300
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $tool = @(Resolve-Tool -Name $FilePath)
    $startInfo.FileName = $tool[0]
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.StandardInputEncoding = [System.Text.UTF8Encoding]::new($false)
    $startInfo.RedirectStandardOutput = $true
    $startInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $startInfo.RedirectStandardError = $true
    foreach ($argument in @($tool | Select-Object -Skip 1) + $Arguments) {
        [void] $startInfo.ArgumentList.Add([string] $argument)
    }

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        [void] $process.Start()
        if ($null -ne $InputText) {
            $process.StandardInput.Write($InputText)
        }
        $process.StandardInput.Close()

        # Read both streams at the same time. Otherwise a program that fills one of them waits for ever.
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $completed = if ($TimeoutSeconds -gt 0) {
            $process.WaitForExit($TimeoutSeconds * 1000)
        } else {
            $process.WaitForExit()
            $true
        }

        if (-not $completed) {
            try { $process.Kill($true) } catch { }
            # What it printed until then tells how far it came.
            $stopped = [System.TimeoutException]::new("Process timed out after $TimeoutSeconds seconds: $FilePath")
            try { if ($stdoutTask.Wait(5000)) { $stopped.Data['StdOut'] = $stdoutTask.Result } } catch { }
            throw $stopped
        }

        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut = $stdoutTask.GetAwaiter().GetResult()
            StdErr = $stderrTask.GetAwaiter().GetResult()
        }
    } finally {
        $process.Dispose()
    }
}

# ------------------------------------------------------------------------------
# Settings: Builder's own, yours, and those of the project
# ------------------------------------------------------------------------------

if (-not (Test-Path -LiteralPath $settingsPath -PathType Leaf)) {
    throw "Shared Builder settings were not found: $settingsPath"
}
if (-not (Test-Path -LiteralPath $projectConfigPath -PathType Leaf)) {
    throw "This solution has no Builder configuration at '$projectConfigPath'. Add a .builder/config.json to the solution or pass -ProjectRoot for a configured solution."
}
$settings = Read-JsonFile -Path $settingsPath
if ($DataFolder -and -not (Test-Path -LiteralPath $DataFolder -PathType Container)) { throw "The data folder was not found: $DataFolder" }
$dataRoot = if ($DataFolder) { (Resolve-Path -LiteralPath $DataFolder).Path } else { $orchestratorRoot }
$localSettingsPath = if ($DataFolder) { Join-Path $dataRoot 'builder-settings.json' } else { Join-Path $orchestratorRoot 'config\settings.local.json' }
if (Test-Path -LiteralPath $localSettingsPath -PathType Leaf) {
    # Your own values, which Git ignores. Only the values you name replace the shared ones.
    foreach ($section in (Read-JsonFile -Path $localSettingsPath).PSObject.Properties) {
        if ($section.Value -isnot [pscustomobject]) { $settings | Add-Member -Force -NotePropertyName $section.Name -NotePropertyValue $section.Value; continue }
        if ($null -eq $settings.PSObject.Properties[$section.Name]) { $settings | Add-Member -NotePropertyName $section.Name -NotePropertyValue ([pscustomobject]@{}) }
        foreach ($entry in $section.Value.PSObject.Properties) { $settings.($section.Name) | Add-Member -Force -NotePropertyName $entry.Name -NotePropertyValue $entry.Value }
    }
}
$projectConfig = Read-JsonFile -Path $projectConfigPath
$config = $projectConfig
$repositoryConfig = Get-OptionalProperty -Object $projectConfig -Name 'repository'
$githubConfig = Get-OptionalProperty -Object $projectConfig -Name 'githubProject'
$modelConfig = Get-OptionalProperty -Object $settings -Name 'model'
$workflowConfig = Get-OptionalProperty -Object $settings -Name 'workflow'
# These two are set again for every card, in Invoke-Run.
$script:UseEscalatedModel = $false
$script:CardModel = ''
# After this moment no new step starts. Windows stops the whole task a little later.
$batchDeadline = [datetime]::UtcNow.AddMinutes([int](Get-OptionalProperty -Object $workflowConfig -Name 'batchMinutes' -Default 50))
$contextConfig = Get-OptionalProperty -Object $projectConfig -Name 'context'
$storageConfig = Get-OptionalProperty -Object $settings -Name 'storage'
$taskPolicyConfig = Get-OptionalProperty -Object $projectConfig -Name 'taskPolicy'
$logRoot = Resolve-ConfiguredPath -Path ([string](Get-OptionalProperty -Object $storageConfig -Name 'logs' -Default 'runs')) -BasePath $dataRoot
$worktreeRoot = Resolve-ConfiguredPath -Path ([string](Get-OptionalProperty -Object $storageConfig -Name 'worktrees' -Default 'worktrees')) -BasePath $dataRoot

# Without these values nothing works, so stop here with a clear message.
foreach ($required in @('owner', 'name', 'baseBranch')) {
    if ([string]::IsNullOrWhiteSpace([string](Get-OptionalProperty -Object $repositoryConfig -Name $required))) {
        throw "Solution Builder configuration must contain repository.$required."
    }
}
foreach ($required in @('owner', 'number', 'statusField', 'readyStatus', 'workingStatus', 'blockedStatus')) {
    if ([string]::IsNullOrWhiteSpace([string](Get-OptionalProperty -Object $githubConfig -Name $required))) {
        throw "Solution Builder configuration must contain githubProject.$required."
    }
}

# ------------------------------------------------------------------------------
# Running programs
# ------------------------------------------------------------------------------

# The end of a long text. Checks print their errors last, so here the end says most.
function Get-TailText {
    param([AllowEmptyString()] [string] $Text, [int] $MaxChars = 6000)

    if ([string]::IsNullOrEmpty($Text)) { return '' }
    if ($Text.Length -le $MaxChars) { return $Text }
    return "...[earlier output omitted]...`n" + $Text.Substring($Text.Length - $MaxChars)
}

# Reads a number from the workflow part of the settings.
function Get-WorkflowNumber {
    param([Parameter(Mandatory)] [string] $Name, [Parameter(Mandatory)] [int] $Default)
    return [int](Get-OptionalProperty -Object $workflowConfig -Name $Name -Default $Default)
}

# Stops with a clear message when a program is not installed.
function Assert-CommandAvailable {
    param([Parameter(Mandatory)] [string] $Name)
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "Required command was not found: $Name"
    }
}

# Runs git. A failure is an error, unless the caller wants to look at the exit code itself.
function Invoke-Git {
    param(
        [Parameter(Mandatory)] [string] $WorkingDirectory,
        [Parameter(Mandatory)] [string[]] $Arguments,
        [switch] $AllowFailure,
        [int] $TimeoutSeconds = 300
    )

    $result = Invoke-ProcessCapture -FilePath 'git' -Arguments $Arguments -WorkingDirectory $WorkingDirectory -TimeoutSeconds $TimeoutSeconds
    if (-not $AllowFailure -and $result.ExitCode -ne 0) {
        throw "git $($Arguments -join ' ') failed with exit code $($result.ExitCode).`n$(Get-ShortText (($result.StdOut + "`n" + $result.StdErr).Trim()) 12000)"
    }
    return $result
}

# Runs the GitHub CLI. A failure is an error, unless AllowFailure is given.
# When GitHub refuses because of too many calls, nothing was changed. Then Builder waits and
# asks again, so that finished work is not lost.
function Invoke-Gh {
    param(
        [Parameter(Mandatory)] [string[]] $Arguments,
        [Parameter(Mandatory)] [string] $WorkingDirectory,
        [switch] $AllowFailure
    )

    $wait = Get-WorkflowNumber -Name 'githubWaitSeconds' -Default 60
    for ($try = 1; ; $try++) {
        $result = Invoke-ProcessCapture -FilePath 'gh' -Arguments $Arguments -WorkingDirectory $WorkingDirectory
        if ($result.ExitCode -eq 0 -or $try -gt 5 -or $result.StdErr -notmatch 'rate limit') { break }
        Write-Host "GitHub gets too many calls. Asking again in $wait seconds."
        Start-Sleep -Seconds $wait
    }
    if (-not $AllowFailure -and $result.ExitCode -ne 0) {
        throw "gh $($Arguments -join ' ') failed with exit code $($result.ExitCode).`n$(Get-ShortText (($result.StdOut + "`n" + $result.StdErr).Trim()) 12000)"
    }
    return $result
}

# ------------------------------------------------------------------------------
# Git and the board
# ------------------------------------------------------------------------------

# Your uncommitted changes in the project. Builder starts no work while there are any.
function Get-GitStatus {
    return (Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('status', '--porcelain')).StdOut.Trim()
}

# The branch that pull requests go to, such as main or master.
function Get-BaseBranch {
    return [string](Get-OptionalProperty -Object $repositoryConfig -Name 'baseBranch')
}

# Fetches the base branch from GitHub and returns its newest commit. It does not touch your files.
function Get-BaseSha {
    $remote = [string](Get-OptionalProperty -Object $repositoryConfig -Name 'remote' -Default 'origin')
    [void](Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('fetch', '--no-tags', $remote, (Get-BaseBranch)) -TimeoutSeconds 1800)
    $result = Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('rev-parse', 'FETCH_HEAD')
    return $result.StdOut.Trim()
}

# Keeps your own copy tidy: updates the base branch and removes the branches of finished runs.
function Update-LocalBranches {
    # Every run makes a branch. Bring the local base branch up to date and remove the
    # branches of finished runs, or they pile up in the user's own checkout.
    # Only call this while holding the worker mutex: then no run is active.
    try {
        $base = Get-BaseBranch
        $baseSha = Get-BaseSha
        # Which branch is checked out in which folder?
        $places = @{}
        $path = $null
        foreach ($line in (Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('worktree', 'list', '--porcelain')).StdOut -split "`r?`n") {
            if ($line -match '^worktree (.+)$') { $path = $Matches[1] }
            elseif ($line -match '^branch refs/heads/(.+)$') { $places[$Matches[1]] = $path }
        }

        if ($places.ContainsKey($base)) {
            $status = (Invoke-Git -WorkingDirectory $places[$base] -Arguments @('status', '--porcelain')).StdOut.Trim()
            $behind = (Invoke-Git -WorkingDirectory $places[$base] -Arguments @('rev-list', '--count', "HEAD..$baseSha")).StdOut.Trim()
            if ($status) { Write-Host "Local $base has uncommitted changes, so it was not updated." }
            elseif ($behind -ne '0') {
                $update = Invoke-Git -WorkingDirectory $places[$base] -Arguments @('merge', '--ff-only', $baseSha) -AllowFailure -TimeoutSeconds 1800
                Write-Host $(if ($update.ExitCode -eq 0) { "Local $base was updated by $behind commits." } else { "Local $base has commits of its own, so it was not updated." })
            }
        }

        $prefix = [string](Get-OptionalProperty -Object $repositoryConfig -Name 'branchPrefix' -Default 'feature')
        $ownRoot = [System.IO.Path]::GetFullPath((Join-Path $worktreeRoot (New-SafeSlug -Text ('{0}-{1}' -f $repositoryConfig.owner, $repositoryConfig.name))))
        foreach ($directory in @(Get-ChildItem -LiteralPath $logRoot -Directory -ErrorAction SilentlyContinue)) {
            $recordPath = Join-Path $directory.FullName 'worktree.json'
            if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf)) { continue }
            $branch = [string](Read-JsonFile -Path $recordPath).Branch
            if (-not $branch.StartsWith("$prefix/") -or $branch -eq $base) { continue }
            if ((Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('show-ref', '--verify', "refs/heads/$branch") -AllowFailure).ExitCode -ne 0) { continue }
            # A branch with a commit that the base branch does not have is kept.
            if ((Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('merge-base', '--is-ancestor', "refs/heads/$branch", $baseSha) -AllowFailure).ExitCode -ne 0) { continue }
            if ($places.ContainsKey($branch)) {
                if (-not [System.IO.Path]::GetFullPath($places[$branch]).StartsWith($ownRoot, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                # The next attempt may continue from the files there, so they stay.
                [void](Invoke-Git -WorkingDirectory $places[$branch] -Arguments @('checkout', '--detach'))
            }
            [void](Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('branch', '-D', $branch))
        }
    } catch {
        Write-Warning "The local branches could not be tidied: $(Get-ShortText -Text $_.Exception.Message -MaxChars 500)"
    }
}

# Reads one card directly from GitHub. The list of the board can be a little behind.
function Get-TaskIssue {
    param([Parameter(Mandatory)] [int] $Number)

    $owner = [string](Get-OptionalProperty -Object $repositoryConfig -Name 'owner')
    $repo = [string](Get-OptionalProperty -Object $repositoryConfig -Name 'name')
    $result = Invoke-Gh -WorkingDirectory $repositoryRoot -Arguments @('issue', 'view', [string]$Number, '--repo', "$owner/$repo", '--json', 'number,title,body,url,state,labels')
    try { return $result.StdOut | ConvertFrom-Json } catch { throw "GitHub issue response was not valid JSON: $($result.StdOut)" }
}

# Reads the issue field "Priority" of every open card. It is part of the card itself,
# so the board needs no field of its own.
function Get-CardPriorities {
    $query = 'query($owner:String!,$name:String!,$endCursor:String){repository(owner:$owner,name:$name){issues(first:100,after:$endCursor,states:OPEN){pageInfo{hasNextPage endCursor} nodes{number issueFieldValues(first:20){nodes{... on IssueFieldNumberValue{value field{... on IssueFieldNumber{name}}}}}}}}}'
    $result = Invoke-Gh -WorkingDirectory $repositoryRoot -Arguments @('api', 'graphql', '--paginate', '-f', "query=$query", '-f', "owner=$($repositoryConfig.owner)", '-f', "name=$($repositoryConfig.name)", '--jq', '.data.repository.issues.nodes[] | .number as $n | .issueFieldValues.nodes[] | select(.field.name == "Priority") | "\($n) \(.value)"') -AllowFailure
    $priorities = @{}
    if ($result.ExitCode -ne 0) {
        # Not every GitHub account has issue fields yet. Any other error must be seen.
        $problem = $result.StdOut + $result.StdErr
        if ($problem -notmatch "(?i)(issueFieldValues|IssueField\w*).{0,80}(doesn't exist|does not exist|undefined|isn't a defined|No such type)|(doesn't exist|No such type).{0,80}IssueField") { throw "The card priorities could not be read. $(Get-ShortText -Text $problem -MaxChars 1000)" }
        return $priorities
    }
    foreach ($line in $result.StdOut -split '\r?\n') {
        $parts = $line.Trim() -split ' '
        if ($parts.Count -eq 2) { $priorities[[int]$parts[0]] = [double]::Parse($parts[1], [Globalization.CultureInfo]::InvariantCulture) }
    }
    return $priorities
}

# Reads the board: its status field and all cards with their status. GitHub counts how much
# every question costs, and allows 5000 points an hour. "gh project item-list" costs about 100
# points for every 100 cards, because it asks for every field. This question costs 1.
function Read-Board {
    $query = 'query($owner:String!,$number:Int!,$field:String!,$endCursor:String){repositoryOwner(login:$owner){...on ProjectV2Owner{projectV2(number:$number){id field(name:$field){...on ProjectV2SingleSelectField{id options{id name}}} items(first:100,after:$endCursor){pageInfo{hasNextPage endCursor} nodes{id fieldValueByName(name:$field){...on ProjectV2ItemFieldSingleSelectValue{name}} content{type:__typename ...on Issue{number title body url state repository{nameWithOwner}}}}}}}}}'
    $result = Invoke-Gh -WorkingDirectory $repositoryRoot -Arguments @('api', 'graphql', '--paginate',
        '-f', "query=$query", '-f', "owner=$($githubConfig.owner)", '-F', "number=$($githubConfig.number)", '-f', "field=$($githubConfig.statusField)",
        '--jq', '.data.repositoryOwner.projectV2 | tojson')
    try {
        # One line for every page of 100 cards.
        $pages = @($result.StdOut -split '\r?\n' | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
        if ($pages.Count -eq 0 -or $null -eq $pages[0]) { throw 'The board was not found.' }
        return [pscustomobject]@{
            Id = $pages[0].id
            Field = $pages[0].field
            Items = @(foreach ($page in $pages) { foreach ($node in $page.items.nodes) {
                $content = $node.content
                [pscustomobject]@{
                    id = $node.id
                    status = [string](Get-OptionalProperty -Object $node.fieldValueByName -Name 'name' -Default '')
                    content = [pscustomobject]@{
                        type = [string](Get-OptionalProperty -Object $content -Name 'type' -Default '')
                        number = [int](Get-OptionalProperty -Object $content -Name 'number' -Default -1)
                        title = [string](Get-OptionalProperty -Object $content -Name 'title' -Default '')
                        body = [string](Get-OptionalProperty -Object $content -Name 'body' -Default '')
                        url = [string](Get-OptionalProperty -Object $content -Name 'url' -Default '')
                        state = [string](Get-OptionalProperty -Object $content -Name 'state' -Default '')
                        repository = [string](Get-OptionalProperty -Object (Get-OptionalProperty -Object $content -Name 'repository') -Name 'nameWithOwner' -Default '')
                    }
                }
            } })
        }
    } catch { throw "The GitHub Project could not be read: $($_.Exception.Message)" }
}

# All cards on the board, in the order in which they are to be done.
function Get-ProjectItems {
    $items = (Read-Board).Items
    # The Priority field on the card orders the queue. Lower runs first. A card
    # without it may still have a "Priority: 40" line in its text.
    $priorities = Get-CardPriorities
    return @($items | Sort-Object -Stable -Property @{ Expression = {
        if ($priorities.ContainsKey($_.content.number)) { return $priorities[$_.content.number] }
        $match = [regex]::Match($_.content.body, '(?im)^Priority:[ \t]*(\d{1,6})')
        if ($match.Success) { [int]$match.Groups[1].Value } else { 1000000 }
    } })
}

# The status of a card on the board, such as Approved.
function Get-ProjectQueueValue {
    param([Parameter(Mandatory)] $Item)

    return [string]$Item.status
}

# Finds a card on the board by its issue number. A board can hold cards of several
# repositories, so the repository must match as well.
function Find-ProjectItemForIssue {
    param([Parameter(Mandatory)] [int] $Number)

    foreach ($item in Get-ProjectItems) {
        $content = Get-OptionalProperty -Object $item -Name 'content'
        $contentRepository = [string](Get-OptionalProperty -Object $content -Name 'repository')
        $expectedRepository = '{0}/{1}' -f $repositoryConfig.owner, $repositoryConfig.name
        if ($null -ne $content -and [int](Get-OptionalProperty -Object $content -Name 'number' -Default -1) -eq $Number -and $contentRepository -eq $expectedRepository) {
            return $item
        }
    }
    return $null
}

# Moves a card to another status on the board.
function Set-ProjectStatus {
    param(
        [Parameter(Mandatory)] [int] $Number,
        [Parameter(Mandatory)] [string] $Status
    )

    $board = Read-Board
    $repository = '{0}/{1}' -f $repositoryConfig.owner, $repositoryConfig.name
    $item = $board.Items | Where-Object { $_.content.number -eq $Number -and $_.content.repository -eq $repository } | Select-Object -First 1
    if ($null -eq $item) { throw "Issue #$Number is not present in the configured GitHub Project." }
    $option = $board.Field.options | Where-Object { $_.name -eq $Status } | Select-Object -First 1
    if ($null -eq $option) { throw "GitHub Project status '$Status' is not an option in '$($githubConfig.statusField)'." }
    $query = 'mutation($project:ID!,$item:ID!,$field:ID!,$option:String!){updateProjectV2ItemFieldValue(input:{projectId:$project,itemId:$item,fieldId:$field,value:{singleSelectOptionId:$option}}){projectV2Item{id}}}'
    [void](Invoke-Gh -WorkingDirectory $repositoryRoot -Arguments @('api', 'graphql', '-f', "query=$query",
        '-f', "project=$($board.Id)", '-f', "item=$($item.id)", '-f', "field=$($board.Field.id)", '-f', "option=$($option.id)"))
}

# Writes a comment on a card. The text goes through a file, so no character in it can be
# mistaken for a part of the command.
function Add-IssueComment {
    param(
        [Parameter(Mandatory)] [int] $Number,
        [Parameter(Mandatory)] [string] $Body,
        [Parameter(Mandatory)] [string] $RunDirectory
    )

    $owner = [string](Get-OptionalProperty -Object $repositoryConfig -Name 'owner')
    $repo = [string](Get-OptionalProperty -Object $repositoryConfig -Name 'name')
    $bodyPath = Join-Path $RunDirectory 'github-comment.md'
    Write-TextFile -Path $bodyPath -Content $Body
    [void](Invoke-Gh -WorkingDirectory $repositoryRoot -Arguments @('issue', 'comment', [string]$Number, '--repo', "$owner/$repo", '--body-file', $bodyPath))
}

# Posts the before and after screenshots of a run on its issue card.
function Add-PictureComment {
    param(
        [Parameter(Mandatory)] [int] $Number,
        [Parameter(Mandatory)] [string] $RunDirectory
    )

    $before = Join-Path $RunDirectory 'baseline'
    # The newest round with pictures. A round whose checks failed has none.
    $after = Get-ChildItem -LiteralPath $RunDirectory -Directory -Filter 'iteration-*' | Sort-Object Name -Descending |
        Where-Object { @(Get-ChildItem -LiteralPath $_.FullName -Filter '*.png' -File).Count -gt 0 } | Select-Object -First 1
    if ($null -eq $after) { return }

    $times = @{}
    foreach ($side in @{ Name = 'before'; Path = $before }, @{ Name = 'after'; Path = $after.FullName }) {
        $statsPath = Join-Path $side.Path 'views.json'
        if (-not (Test-Path -LiteralPath $statsPath -PathType Leaf)) { continue }
        foreach ($view in @((Read-JsonFile -Path $statsPath).views)) { $times["$($side.Name)/$($view.name)"] = '{0:N1} ms' -f [double]$view.gpuMs }
    }

    $runName = Split-Path -Leaf $RunDirectory
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('## Pictures from before and after')
    $lines.Add('')
    $lines.Add("Run $runName, $($after.Name). The time is what the graphics chip needs for one picture; lower is faster.")
    $lines.Add('')
    $lines.Add('| View | Before | After |')
    $lines.Add('| --- | --- | --- |')
    $attachments = @()
    foreach ($picture in Get-ChildItem -LiteralPath $after.FullName -Filter '*.png' -File | Sort-Object { [int]([regex]::Match($_.Name, '^\d+').Value + '0') }, Name) {
        $cells = foreach ($side in @{ Name = 'before'; Path = (Join-Path $before $picture.Name) }, @{ Name = 'after'; Path = $picture.FullName }) {
            if (-not (Test-Path -LiteralPath $side.Path -PathType Leaf)) { 'No picture'; continue }
            $reference = './' + ([System.IO.Path]::GetRelativePath($RunDirectory, $side.Path) -replace '\\', '/')
            $attachments += @('--attach', $side.Path)
            "![$($picture.BaseName) $($side.Name)]($reference)<br>$($times["$($side.Name)/$($picture.BaseName)"])"
        }
        $lines.Add("| $($picture.BaseName) | $($cells[0]) | $($cells[1]) |")
    }

    # The references in the text are relative to the folder of this file.
    $bodyPath = Join-Path $RunDirectory 'github-pictures.md'
    Write-TextFile -Path $bodyPath -Content ($lines -join [Environment]::NewLine)
    $repository = '{0}/{1}' -f $repositoryConfig.owner, $repositoryConfig.name
    [void](Invoke-Gh -WorkingDirectory $RunDirectory -Arguments (@('issue', 'comment', [string]$Number, '--repo', $repository, '--body-file', $bodyPath) + $attachments))
}

# ------------------------------------------------------------------------------
# Starting a run
# ------------------------------------------------------------------------------

# Reads the files with the rules of your project (context.files). They go into every prompt.
# The run keeps a copy, so that you can see later what the model was told.
function Get-ContextSnapshot {
    param(
        [Parameter(Mandatory)] [string] $RunDirectory,
        [Parameter(Mandatory)] [string] $WorktreePath
    )

    $files = Get-OptionalProperty -Object $contextConfig -Name 'files' -Default @()
    $maxBytes = [int](Get-OptionalProperty -Object $contextConfig -Name 'maxFileBytes' -Default 80000)
    $snapshot = [System.Collections.Generic.List[object]]::new()
    $rendered = [System.Text.StringBuilder]::new()
    foreach ($relative in @($files)) {
        $path = Join-Path $WorktreePath ([string]$relative)
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Configured context file was not found: $relative"
        }
        $item = Get-Item -LiteralPath $path
        if ($item.Length -gt $maxBytes) {
            throw "Configured context file is larger than context.maxFileBytes: $relative ($($item.Length) bytes)"
        }
        $content = Get-Content -Raw -LiteralPath $path
        $hash = Get-Sha256 -Path $path
        $snapshot.Add([ordered]@{ path = [string]$relative; sha256 = $hash; content = $content })
        [void]$rendered.AppendLine("===== $relative =====")
        [void]$rendered.AppendLine($content)
        [void]$rendered.AppendLine()
    }
    Write-JsonFile -Path (Join-Path $RunDirectory 'context.json') -Value $snapshot
    return [pscustomobject]@{ Manifest = $snapshot; Rendered = $rendered.ToString() }
}

# The name of a run: date and time, and eight random characters. Names sort by time, and
# other functions rely on that.
function New-RunId {
    return ('{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), ([guid]::NewGuid().ToString('N').Substring(0, 8)))
}

# Turns a title into a short text that is safe in branch names and paths.
function New-SafeSlug {
    param([Parameter(Mandatory)] [string] $Text)
    $slug = $Text.ToLowerInvariant() -replace '[^a-z0-9]+', '-'
    $slug = $slug.Trim('-')
    if ($slug.Length -gt 58) { $slug = $slug.Substring(0, 58).Trim('-') }
    if ([string]::IsNullOrWhiteSpace($slug)) { $slug = 'task' }
    return $slug
}

# Writes down what this run is about: the text of the card, the commit it started from and
# the rules. Later attempts compare this text to see whether the card was changed.
function New-TaskManifest {
    param(
        [Parameter(Mandatory)] [string] $RunId,
        [Parameter(Mandatory)] [string] $RunDirectory,
        [Parameter(Mandatory)] [string] $WorktreePath,
        [Parameter(Mandatory)] [string] $BaseSha,
        [int] $Number
    )

    $issue = if ($Number -gt 0) { Get-TaskIssue -Number $Number } else { $null }
    if ($null -eq $issue -or [string]$issue.state -ne 'OPEN') { throw 'The GitHub Project item no longer points to an open issue.' }
    $context = Get-ContextSnapshot -RunDirectory $RunDirectory -WorktreePath $WorktreePath
    $manifest = [ordered]@{
        schemaVersion = 1
        runId = $RunId
        repository = [ordered]@{
            path = $repositoryRoot
            name = "$((Get-OptionalProperty -Object $repositoryConfig -Name 'owner'))/$((Get-OptionalProperty -Object $repositoryConfig -Name 'name'))"
            baseBranch = Get-BaseBranch
            baseSha = $baseSha
        }
        issue = [ordered]@{
            number = [int]$issue.number
            title = [string]$issue.title
            body = [string](Get-OptionalProperty -Object $issue -Name 'body' -Default '')
            url = [string]$issue.url
            state = [string](Get-OptionalProperty -Object $issue -Name 'state' -Default '')
        }
        instructions = $context.Manifest
        createdUtc = (Get-Date).ToUniversalTime().ToString('o')
    }
    Write-JsonFile -Path (Join-Path $RunDirectory 'manifest.json') -Value $manifest
    return [pscustomobject]@{ Data = $manifest; Context = $context.Rendered; Issue = $issue; BaseSha = $baseSha }
}

# Makes the private copy in which a card is built, with a branch of its own. Your own copy
# of the project is not touched.
function New-Worktree {
    param(
        [Parameter(Mandatory)] [string] $RunId,
        [Parameter(Mandatory)] [string] $Title,
        [Parameter(Mandatory)] [string] $BaseSha
    )

    $sourceStatus = Get-GitStatus
    if (-not [string]::IsNullOrWhiteSpace($sourceStatus)) {
        throw "The source checkout is not clean. Preserving existing changes; refusing to start a worktree run.`n$sourceStatus"
    }

    $prefix = [string](Get-OptionalProperty -Object $repositoryConfig -Name 'branchPrefix' -Default 'feature')
    $branch = "$prefix/$(New-SafeSlug -Text $Title)-$($RunId.Substring($RunId.Length - 8))"
    $projectWorktreeRoot = Join-Path $worktreeRoot (New-SafeSlug -Text ('{0}-{1}' -f $repositoryConfig.owner, $repositoryConfig.name))
    $path = Join-Path $projectWorktreeRoot $RunId
    if (Test-Path -LiteralPath $path) { throw "Refusing to reuse existing worktree path: $path" }
    New-Item -ItemType Directory -Force -Path $projectWorktreeRoot | Out-Null

    $existingBranch = Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('show-ref', '--verify', "refs/heads/$branch") -AllowFailure
    if ($existingBranch.ExitCode -eq 0) { throw "Branch already exists; refusing to reuse it: $branch" }
    [void](Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('worktree', 'add', '-b', $branch, $path, $BaseSha))
    return [pscustomobject]@{ Path = (Resolve-Path -LiteralPath $path).Path; Branch = $branch }
}

# Collects everything that changed since the base commit, for the reviewer.
function Get-WorktreeSnapshot {
    param(
        [Parameter(Mandatory)] [string] $WorktreePath,
        [Parameter(Mandatory)] [string] $BaseSha
    )

    # Report the changes Git would commit. Importers can rewrite CRLF files
    # as LF without changing the normalized content.
    $status = (Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('diff', '--name-status', $BaseSha)).StdOut.Trim()
    $diffResult = Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('diff', '--no-ext-diff', '--unified=20', $BaseSha)
    $diff = $diffResult.StdOut
    $maxBytes = [int](Get-OptionalProperty -Object $contextConfig -Name 'maxDiffBytes' -Default 180000)
    if ([Text.Encoding]::UTF8.GetByteCount($diff) -gt $maxBytes) {
        $diff = Get-ShortText -Text $diff -MaxChars ([Math]::Max(1000, [int]($maxBytes * 0.9)))
    }

    $untracked = @((Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('ls-files', '--others', '--exclude-standard')).StdOut -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $untrackedText = [System.Text.StringBuilder]::new()
    foreach ($relative in $untracked) {
        $filePath = Join-Path $WorktreePath $relative
        if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) { continue }
        $item = Get-Item -LiteralPath $filePath
        [void]$untrackedText.AppendLine("===== UNTRACKED: $relative =====")
        if ($item.Length -gt 1000000) {
            [void]$untrackedText.AppendLine('[binary or oversized file omitted]')
        } else {
            try { [void]$untrackedText.AppendLine((Get-Content -Raw -LiteralPath $filePath)) } catch { [void]$untrackedText.AppendLine('[unreadable file omitted]') }
        }
        [void]$untrackedText.AppendLine()
    }

    return [ordered]@{
        status = $status
        diff = $diff
        untracked = $untrackedText.ToString()
    }
}

# ------------------------------------------------------------------------------
# Checks, pictures and speed
# ------------------------------------------------------------------------------

# The checks (gates) of your project that belong to this stage.
function Get-StageGates {
    param([ValidateSet('All', 'Early', 'Late')] [string] $Stage = 'All')
    foreach ($gate in @((Get-OptionalProperty -Object $config -Name 'gates' -Default @()))) {
        $late = [bool](Get-OptionalProperty -Object $gate -Name 'afterReview' -Default $false)
        if ($Stage -eq 'All' -or $late -eq ($Stage -eq 'Late')) { $gate }
    }
}

# Runs your checks (gates) and records the results. It does not stop at the first
# failure, because the implementer can then repair all errors at once.
function Invoke-Gates {
    param(
        [Parameter(Mandatory)] [string] $WorktreePath,
        [Parameter(Mandatory)] [string] $IterationDirectory,
        # Early: the checks before the review. Late: the ones with "afterReview", which are too slow to run on code that may still change.
        [ValidateSet('All', 'Early', 'Late')] [string] $Stage = 'All',
        [string] $FileName = 'validation.json'
    )

    $results = [System.Collections.Generic.List[object]]::new()
    $allPassed = $true
    foreach ($gate in @(Get-StageGates -Stage $Stage)) {
        $name = [string](Get-OptionalProperty -Object $gate -Name 'name')
        $command = [string](Get-OptionalProperty -Object $gate -Name 'command')
        $arguments = @((Get-OptionalProperty -Object $gate -Name 'arguments' -Default @()) | ForEach-Object { [string]$_ })
        $started = Get-Date
        try {
            $result = Invoke-ProcessCapture -FilePath $command -Arguments $arguments -WorkingDirectory $WorktreePath -TimeoutSeconds (Get-WorkflowNumber -Name 'gateTimeoutSeconds' -Default 900)
        } catch {
            $result = [pscustomobject]@{ ExitCode = -1; StdOut = [string]$_.Exception.Data['StdOut']; StdErr = $_.Exception.Message }
        }
        $stdoutPath = Join-Path $IterationDirectory "$name.stdout.log"
        $stderrPath = Join-Path $IterationDirectory "$name.stderr.log"
        Write-TextFile -Path $stdoutPath -Content $result.StdOut
        Write-TextFile -Path $stderrPath -Content $result.StdErr
        $passed = $result.ExitCode -eq 0
        if (-not $passed) { $allPassed = $false }
        $results.Add([ordered]@{
            name = $name
            command = $command
            arguments = $arguments
            exitCode = $result.ExitCode
            passed = $passed
            startedUtc = $started.ToUniversalTime().ToString('o')
            completedUtc = (Get-Date).ToUniversalTime().ToString('o')
            stdout = Get-TailText -Text $result.StdOut
            stderr = Get-TailText -Text $result.StdErr
        })
    }
    $summary = [ordered]@{ allPassed = $allPassed; gates = $results }
    Write-JsonFile -Path (Join-Path $IterationDirectory $FileName) -Value $summary
    return $summary
}

# Puts protected files back as they were, and returns their names.
function Reset-ProtectedPaths {
    param([Parameter(Mandatory)] [string] $WorktreePath, [Parameter(Mandatory)] [string] $BaseSha)

    # The implementer must not change the checks that judge its own work.
    $reverted = [System.Collections.Generic.List[string]]::new()
    foreach ($relative in @(Get-OptionalProperty -Object $config -Name 'protectedPaths' -Default @())) {
        $difference = Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('diff', '--quiet', $BaseSha, '--', [string]$relative) -AllowFailure
        if ($difference.ExitCode -eq 0) { continue }
        [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('checkout', $BaseSha, '--', [string]$relative) -AllowFailure)
        $reverted.Add([string]$relative)
    }
    return @($reverted)
}

# Undoes changes that are only about line endings.
function Reset-LineEndingNoise {
    param([Parameter(Mandatory)] [string] $WorktreePath, [Parameter(Mandatory)] [string] $BaseSha)

    # Some tools rewrite tracked files with different line endings only, such as the
    # .import files of Godot. The project names these files in lineEndingNoise.
    $patterns = @(Get-OptionalProperty -Object $config -Name 'lineEndingNoise' -Default @() | ForEach-Object { [string]$_ })
    if ($patterns.Count -eq 0) { return }
    $modified = (Invoke-Git -WorkingDirectory $WorktreePath -Arguments (@('ls-files', '--modified', '--') + $patterns)).StdOut -split "`r?`n" | Where-Object { $_ } | Select-Object -Unique
    foreach ($relative in @($modified)) {
        $difference = Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('diff', '--quiet', '--ignore-cr-at-eol', $BaseSha, '--', $relative) -AllowFailure
        if ($difference.ExitCode -eq 0) {
            [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('checkout', $BaseSha, '--', $relative) -AllowFailure)
        }
    }
}

# Tells the implementer which checks failed, with their output.
function New-GateFeedback {
    param([Parameter(Mandatory)] $Validation, [AllowEmptyCollection()] [string[]] $Reverted = @())

    $text = [System.Text.StringBuilder]::new()
    [void]$text.AppendLine('Builder ran the project checks on your current worktree and they FAILED. Your earlier edits are still there. All failed checks are listed below. Fix every one of them, then look for the same mistakes elsewhere in the files you changed. Do not start over.')
    if (@($Reverted).Count -gt 0) {
        [void]$text.AppendLine("Builder reverted your edits to these protected files: $($Reverted -join ', '). Do not edit them.")
    }
    foreach ($gate in @($Validation.gates | Where-Object { -not $_.passed })) {
        [void]$text.AppendLine("===== FAILED CHECK: $($gate.name) (exit $($gate.exitCode)) =====")
        [void]$text.AppendLine([string]$gate.stdout)
        [void]$text.AppendLine([string]$gate.stderr)
    }
    return $text.ToString()
}

# Runs the project's own command for pictures, if it has one, and returns the picture files.
function Invoke-CaptureStep {
    param(
        [Parameter(Mandatory)] [string] $WorktreePath,
        [Parameter(Mandatory)] [string] $Destination,
        # Only these views, for a project that names an environment variable in speedCheck.viewsVariable. Empty means all.
        [string[]] $Views = @()
    )

    # Optional rendered screenshots. A capture problem never fails a card.
    $capture = Get-OptionalProperty -Object $config -Name 'capture'
    if ($null -eq $capture) { return @() }
    try {
        $source = Join-Path $WorktreePath ([string]$capture.outputDirectory)
        if (Test-Path -LiteralPath $source) { Get-ChildItem -LiteralPath $source -File | Remove-Item -Force }
        $arguments = @($capture.arguments | ForEach-Object { [string]$_ })
        $variable = [string](Get-OptionalProperty -Object (Get-OptionalProperty -Object $config -Name 'speedCheck') -Name 'viewsVariable' -Default '')
        try {
            if ($variable -and $Views.Count -gt 0) { [Environment]::SetEnvironmentVariable($variable, ($Views -join ',')) }
            $result = Invoke-ProcessCapture -FilePath ([string]$capture.command) -Arguments $arguments -WorkingDirectory $WorktreePath -TimeoutSeconds 240
        } finally {
            if ($variable) { [Environment]::SetEnvironmentVariable($variable, $null) }
        }
        Write-TextFile -Path (Join-Path $Destination 'capture.log') -Content ($result.StdOut + "`n" + $result.StdErr)
        if (-not (Test-Path -LiteralPath $source)) { return @() }
        Get-ChildItem -LiteralPath $source -File | Copy-Item -Destination $Destination -Force
        return @(Get-ChildItem -LiteralPath $Destination -Filter '*.png' -File | Sort-Object Name | ForEach-Object { $_.FullName })
    } catch {
        Write-TextFile -Path (Join-Path $Destination 'capture-error.log') -Content $_.Exception.ToString()
        return @()
    }
}

# A smaller difference between two averages is chance.
$averageNoise = 0.2

# From which difference on is a view measured again?
# A card that allows less than the configured difference is measured again from its
# own limit on. Otherwise one unlucky measurement would send a good card back.
function Get-SpeedCheckLimit {
    param(
        [Parameter(Mandatory)] [double] $Configured,
        [string] $CardText = ''
    )

    $limit = $Configured
    # The card may say, for example, "at most 0.5 ms slower". The strictest value wins.
    foreach ($match in [regex]::Matches($CardText, '(\d+(?:\.\d+)?)\s*ms\s+slower')) {
        $value = [double]::Parse($match.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture)
        if ($value -gt 0) { $limit = [Math]::Min($limit, $value) }
    }
    return $limit
}

# The middle one of the values, or the average of the two in the middle.
function Get-MiddleValue {
    param([Parameter(Mandatory)] [double[]] $Values)

    $sorted = @($Values | Sort-Object)
    $half = [Math]::Floor($sorted.Count / 2)
    if ($sorted.Count % 2) { return $sorted[$half] }
    return ($sorted[$half - 1] + $sorted[$half]) / 2
}

# Did the same version give very different times for a view?
# Then something else used the computer during one of the measurements.
function Test-UnsteadyTimes {
    param(
        [Parameter(Mandatory)] [object[]] $Rounds,
        [Parameter(Mandatory)] [double] $Limit
    )

    foreach ($name in $Rounds[0].Keys) {
        $range = $Rounds | Where-Object { $_.ContainsKey($name) } | ForEach-Object { $_[$name] } | Measure-Object -Minimum -Maximum
        if ($range.Maximum - $range.Minimum -gt $Limit) { return $true }
    }
    return $false
}

# Which views must be measured again? Every view that may be slower, and three ordinary ones as a
# control. The middle difference of all views shows how far the computer itself drifted between the two
# measurements, so a view that is slower than the others counts as well. Empty means: measure all.
function Select-SpeedViews {
    param(
        [Parameter(Mandatory)] [hashtable] $Before,
        [Parameter(Mandatory)] [hashtable] $After,
        [Parameter(Mandatory)] [double] $Limit
    )

    $names = @($After.Keys | Where-Object { $Before.ContainsKey($_) } | Sort-Object)
    if ($names.Count -eq 0) { return @() }
    $drift = Get-MiddleValue -Values @($names | ForEach-Object { $After[$_] - $Before[$_] })
    $suspect = @($names | Where-Object { $difference = $After[$_] - $Before[$_]; [Math]::Max($difference, $difference - $drift) -gt $Limit / 2 })
    $control = @($names | Where-Object { $_ -notin $suspect } | Sort-Object { [Math]::Abs($After[$_] - $Before[$_] - $drift) } | Select-Object -First 3)
    # Little to win, or nothing to compare with.
    if ($suspect.Count -eq 0 -or $control.Count -lt 3 -or ($suspect.Count + 3) * 3 -gt $names.Count * 2) { return @() }
    return @($suspect + $control)
}

# Drawing times drift by several milliseconds within an hour. When a view looks slower,
# measure the old and the new version again, in turns. Do the same when most views look
# faster: a slow moment before the change could hide a real slowdown. This only makes the
# numbers comparable; the limit in the card stays the same. When the same version gives
# very different times, both are measured a third time, and the middle value counts, so one
# disturbed measurement can neither block a good card nor hide a slow one. Returns a note for the reviewer.
function Invoke-SpeedCheck {
    param(
        [Parameter(Mandatory)] [string] $WorktreePath,
        [Parameter(Mandatory)] [string] $BaseSha,
        [Parameter(Mandatory)] [string] $BaselineDirectory,
        [Parameter(Mandatory)] [string] $IterationDirectory,
        [string] $CardText = ''
    )

    $compare = Get-OptionalProperty -Object $config -Name 'speedCheck'
    $beforePath = Join-Path $BaselineDirectory 'views.json'
    $afterPath = Join-Path $IterationDirectory 'views.json'
    if ($null -eq $compare -or -not (Test-Path -LiteralPath $beforePath -PathType Leaf) -or -not (Test-Path -LiteralPath $afterPath -PathType Leaf)) { return '' }
    $basePath = "$WorktreePath-base"
    $directory = Join-Path $IterationDirectory 'speed-check'
    try {
        # A small difference in one view says nothing, so most runs stop here.
        $before = Get-ViewTimes -Path $beforePath
        $after = Get-ViewTimes -Path $afterPath
        $limit = Get-SpeedCheckLimit -Configured ([double](Get-OptionalProperty -Object $compare -Name 'milliseconds' -Default 1.0)) -CardText $CardText
        $slower = @($after.Keys | Where-Object { $before.ContainsKey($_) -and $after[$_] - $before[$_] -gt $limit })
        $common = @($after.Keys | Where-Object { $before.ContainsKey($_) })
        $faster = @($common | Where-Object { $before[$_] - $after[$_] -gt $limit })
        # Is the average of all views over the limit for the whole program, and higher than before?
        $maximum = [double](Get-OptionalProperty -Object $compare -Name 'maxAverageMilliseconds' -Default 0)
        $averageBefore = ($common | ForEach-Object { $before[$_] } | Measure-Object -Average).Average
        $averageAfter = ($common | ForEach-Object { $after[$_] } | Measure-Object -Average).Average
        $overall = $maximum -gt 0 -and $common.Count -gt 0 -and $averageAfter -gt $maximum -and $averageAfter - $averageBefore -gt $averageNoise
        if ($slower.Count -eq 0 -and $faster.Count * 2 -le $common.Count -and -not $overall) { return '' }
        $reason = if ($slower.Count -gt 0) { 'Some views look slower' } elseif ($overall) { 'The program as a whole looks slower than its limit' } else { 'Most views look faster, which can hide a real slowdown' }
        if (($batchDeadline - [datetime]::UtcNow).TotalMinutes -lt (Get-WorkflowNumber -Name 'speedCheckMinutes' -Default 10)) {
            return "$reason, but there was no time to measure both versions again. Times taken at different moments can differ by several milliseconds."
        }
        # Only the views in doubt. All of them when everything looks faster, or near the limit for the whole program.
        $chosen = @()
        if ([string](Get-OptionalProperty -Object $compare -Name 'viewsVariable' -Default '') -and $slower.Count -gt 0 -and $faster.Count * 2 -le $common.Count -and
            ($maximum -le 0 -or $averageAfter -le $maximum * 0.9)) { $chosen = @(Select-SpeedViews -Before $before -After $after -Limit $limit) }
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
        [void](Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('worktree', 'add', '--detach', $basePath, $BaseSha))
        foreach ($step in @($compare.prepare)) {
            $result = Invoke-ProcessCapture -FilePath ([string]$step.command) -Arguments @($step.arguments | ForEach-Object { [string]$_ }) -WorkingDirectory $basePath -TimeoutSeconds 300
            if ($result.ExitCode -ne 0) { throw "Preparing the old version failed.`n$(Get-TailText -Text ($result.StdOut + "`n" + $result.StdErr))" }
        }
        Write-Host "Measuring the speed of the old and the new version in turns$(if ($chosen.Count -gt 0) { ", $($chosen.Count) of $($common.Count) views" })."
        $rounds = @{ old = @(); new = @() }
        # The first round only fills the caches of the old version. It is not used.
        foreach ($turn in 'old-0', 'new-1', 'old-1', 'new-2', 'old-2', 'new-3', 'old-3') {
            # The third pair is only needed when the first two disagree.
            if ($turn -eq 'new-3') {
                if (-not ((Test-UnsteadyTimes -Rounds $rounds.old -Limit $limit) -or (Test-UnsteadyTimes -Rounds $rounds.new -Limit $limit))) { break }
                Write-Host 'The times of one version differ too much. Measuring both a third time.'
            }
            $side, $round = $turn -split '-'
            $target = Join-Path $directory $turn
            New-Item -ItemType Directory -Force -Path $target | Out-Null
            [void](Invoke-CaptureStep -WorktreePath $(if ($side -eq 'old') { $basePath } else { $WorktreePath }) -Destination $target -Views $chosen)
            $timesPath = Join-Path $target 'views.json'
            if (-not (Test-Path -LiteralPath $timesPath -PathType Leaf)) { throw "The capture $turn gave no times." }
            if ($round -ne '0') { $rounds[$side] += , (Get-ViewTimes -Path $timesPath) }
        }
        $views = @(foreach ($name in $after.Keys | Where-Object { $chosen.Count -eq 0 -or $_ -in $chosen } | Sort-Object) {
            $old = @($rounds.old | Where-Object { $_.ContainsKey($name) } | ForEach-Object { $_[$name] })
            $new = @($rounds.new | Where-Object { $_.ContainsKey($name) } | ForEach-Object { $_[$name] })
            if ($old.Count -eq 0 -or $new.Count -eq 0) { continue }
            $oldTime = Get-MiddleValue -Values $old
            $newTime = Get-MiddleValue -Values $new
            [ordered]@{ view = $name; beforeMs = [Math]::Round($oldTime, 2); afterMs = [Math]::Round($newTime, 2); differenceMs = [Math]::Round($newTime - $oldTime, 2) }
        })
        if ($views.Count -eq 0) { throw 'No view could be compared.' }
        Write-JsonFile -Path (Join-Path $IterationDirectory 'speed-check.json') -Value $views
        $note = "$reason, so Builder measured the old and the new version again in turns, $($rounds.new.Count) times each. These numbers are comparable. Use them, and not the two lists above, for every speed limit in the card: " + ($views | ConvertTo-Json -Depth 5)
        if ($chosen.Count -gt 0) { $note += "`nThe other views were not measured again: in the lists above none of them was more than $($limit / 2) ms slower, also not compared with the other views. They meet the speed limit." }
        return $note
    } catch {
        Write-TextFile -Path (Join-Path $IterationDirectory 'speed-check-error.log') -Content $_.Exception.ToString()
        return 'The times before and after differ, but measuring both versions again failed. Times taken at different moments can differ by several milliseconds.'
    } finally {
        # Only the copy that this function made is removed.
        if (Test-Path -LiteralPath $basePath) {
            [void](Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('worktree', 'remove', '--force', $basePath) -AllowFailure)
        }
    }
}

# The limit for the game as a whole. Many cards that each cost a little can make it slow, and no
# single card is to blame. When the average of all views is over speedCheck.maxAverageMilliseconds,
# only a change that adds no cost may pass. Uses only times that were measured in turns.
function Get-SpeedCeilingFinding {
    param([Parameter(Mandatory)] [string] $IterationDirectory)

    $maximum = [double](Get-OptionalProperty -Object (Get-OptionalProperty -Object $config -Name 'speedCheck') -Name 'maxAverageMilliseconds' -Default 0)
    $path = Join-Path $IterationDirectory 'speed-check.json'
    if ($maximum -le 0 -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    $views = @(Read-JsonFile -Path $path)
    # The average counts only when all views were measured. A part is only measured when the average is well below the limit.
    $allPath = Join-Path $IterationDirectory 'views.json'
    if ((Test-Path -LiteralPath $allPath -PathType Leaf) -and $views.Count * 3 -le (Get-ViewTimes -Path $allPath).Count * 2) { return $null }
    $before = [Math]::Round(($views | Measure-Object -Property beforeMs -Average).Average, 2)
    $after = [Math]::Round(($views | Measure-Object -Property afterMs -Average).Average, 2)
    if ($after -le $maximum -or $after - $before -le $averageNoise) { return $null }
    return [pscustomobject]@{
        id = 'TOTAL-SPEED'; severity = 'high'; title = 'The program as a whole is too slow for a change that adds cost'; file = ''; line = 0
        explanation = "The average of all views went from $before to $after ms. The limit of the project is $maximum ms."
        suggestedFix = "Make this change cheaper, or remove cost elsewhere in the files of this card, until the average is at most $maximum ms or not higher than before."
    }
}

# Reads the drawing time of each view from a views.json file.
function Get-ViewTimes {
    param([Parameter(Mandatory)] [string] $Path)
    $times = @{}
    foreach ($view in @((Read-JsonFile -Path $Path).views)) { $times[[string]$view.name] = [double]$view.gpuMs }
    return $times
}

# ------------------------------------------------------------------------------
# Reasons to pause the queue
# ------------------------------------------------------------------------------

# The marker file for a base commit that fails its own checks.
function Get-BrokenBasePath {
    param([Parameter(Mandatory)] [string] $BaseSha)
    return Join-Path $logRoot "base-broken-$BaseSha.txt"
}

# Remembers that exactly these files passed all checks. A Git tree is the fingerprint of all
# files in a commit, so two commits with the same tree have the same content.
function Add-TestedVersion {
    param([Parameter(Mandatory)] [string] $WorktreePath, [string] $Commit = 'HEAD')
    $tree = (Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('rev-parse', "$Commit^{tree}")).StdOut.Trim()
    Add-Content -LiteralPath (Join-Path $logRoot 'tested-versions.txt') -Value "$tree $([datetime]::UtcNow.ToString('o'))"
}

# Did exactly these files pass all checks in the last hours? The setting testedVersionHours says
# how many; 0 means that the checks always run. A result gets old, because the programs on the
# computer may have changed in the meantime.
function Test-VersionTested {
    param([Parameter(Mandatory)] [string] $BaseSha)
    $hours = Get-WorkflowNumber -Name 'testedVersionHours' -Default 0
    if ($hours -le 0) { return $false }
    $path = Join-Path $logRoot 'tested-versions.txt'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
    $tree = (Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('rev-parse', "$BaseSha^{tree}")).StdOut.Trim()
    foreach ($line in Get-Content -LiteralPath $path) {
        $known, $time = $line -split ' ', 2
        $when = [datetimeoffset]::MinValue
        if ($known -eq $tree -and [datetimeoffset]::TryParse($time, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$when) -and
            $when -gt [datetimeoffset]::UtcNow.AddHours(-$hours)) { return $true }
    }
    return $false
}

# Makes a new copy ready for pictures and quick compiles without running the checks. Returns
# false when this project needs the checks for that, or when a step failed.
function Initialize-TestedCopy {
    param([Parameter(Mandatory)] [string] $WorktreePath)
    $steps = Get-OptionalProperty -Object (Get-OptionalProperty -Object $config -Name 'speedCheck') -Name 'prepare'
    if ($null -eq $steps) {
        return $null -eq (Get-OptionalProperty -Object $config -Name 'capture') -and $null -eq (Get-OptionalProperty -Object $config -Name 'quickCompile')
    }
    foreach ($step in @($steps)) {
        try { $result = Invoke-ProcessCapture -FilePath ([string]$step.command) -Arguments @($step.arguments | ForEach-Object { [string]$_ }) -WorkingDirectory $WorktreePath -TimeoutSeconds 300 }
        catch { return $false }
        if ($result.ExitCode -ne 0) { return $false }
    }
    return $true
}

# Did this base commit fail its own checks in the last 20 minutes? Then no card can succeed.
function Test-BaseBroken {
    param([Parameter(Mandatory)] [string] $BaseSha)
    $path = Get-BrokenBasePath -BaseSha $BaseSha
    return (Test-Path -LiteralPath $path -PathType Leaf) -and
        (Get-Item -LiteralPath $path).LastWriteTimeUtc -gt [datetime]::UtcNow.AddMinutes(-20)
}

# Codex reports a used-up plan as an error event such as "You've hit your usage
# limit. ... try again at 3:20 PM." Only error events count, not text in a card.
function Get-UsageLimitMessage {
    param([AllowEmptyString()] [string] $StdOut)

    foreach ($line in $StdOut -split '\r?\n') {
        if ($line -match '^\s*\{"type":"(error|turn\.failed)"' -and $line -match 'hit your usage limit') { return $line }
    }
    return ''
}

# Works out from the message of Codex when the usage limit ends.
function Get-UsageLimitEnd {
    param([AllowEmptyString()] [string] $Message, [datetime] $Now = (Get-Date))

    # Without a readable time, look again in an hour. Never wait more than six
    # hours at once, so extra credits or a wrong time cannot stop the queue long.
    $end = $Now.AddHours(1)
    $match = [regex]::Match($Message, '(?i)try again at ([^"\\]*?\d{1,2}:\d{2}\s*[AP]M)')
    if ($match.Success) {
        $text = $match.Groups[1].Value -replace '(?<=\d)(st|nd|rd|th)\b', ''
        $parsed = [datetime]::MinValue
        if ([datetime]::TryParse($text, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
            if ($text -match '^\s*\d{1,2}:') {
                $parsed = $Now.Date + $parsed.TimeOfDay
                if ($parsed -le $Now) { $parsed = $parsed.AddDays(1) }
            }
            if ($parsed -gt $Now) { $end = $parsed.AddMinutes(2) }
        }
    }
    $latest = $Now.AddHours(6)
    return $(if ($end -gt $latest) { $latest } else { $end })
}

# The file that remembers until when the limit lasts. Delete it to start again sooner.
function Get-UsageLimitPath { return Join-Path $logRoot 'usage-limit-until.txt' }

# Returns the end of the current usage limit, or $null when Codex may be used.
function Get-ActiveUsageLimit {
    $path = Get-UsageLimitPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    $end = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse((Get-Content -Raw -LiteralPath $path).Trim(), [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$end) -and
        $end -gt [datetimeoffset]::Now) { return $end.LocalDateTime }
    return $null
}

# ------------------------------------------------------------------------------
# Attempts, and continuing earlier work
# ------------------------------------------------------------------------------

# Counts the earlier attempts at this card by reading the folders of all runs. Attempts that
# say nothing about the card itself do not count.
function Get-AttemptCount {
    param([Parameter(Mandatory)] [int] $Number, [AllowEmptyString()] [string] $Body)

    # Editing the card text resets the count, because the task is then a new one.
    # Spaces and line breaks do not count as a change.
    $wanted = $Body -replace '\s+', ' '
    $repository = '{0}/{1}' -f $repositoryConfig.owner, $repositoryConfig.name
    $count = 0
    $timeLimited = 0
    foreach ($directory in Get-ChildItem -LiteralPath $logRoot -Directory -ErrorAction SilentlyContinue) {
        $path = Join-Path $directory.FullName 'manifest.json'
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        # A run that stopped on the Codex usage limit says nothing about the card.
        if (Test-Path -LiteralPath (Join-Path $directory.FullName 'usage-limit.log') -PathType Leaf) { continue }
        # A draft is only the first writing pass. The attempt starts with the run that tests it.
        if (Test-Path -LiteralPath (Join-Path $directory.FullName 'draft.json') -PathType Leaf) { continue }
        # A run that stopped because the base branch failed its own checks never
        # started an implementer, so it says nothing about the card either.
        $errorPath = Join-Path $directory.FullName 'error.log'
        if ((Test-Path -LiteralPath $errorPath -PathType Leaf) -and
            (Select-String -LiteralPath $errorPath -SimpleMatch 'fails its own checks before any change' -Quiet)) { continue }
        try {
            $manifest = Read-JsonFile -Path $path
            if ([int]$manifest.issue.number -eq $Number -and [string]$manifest.repository.name -eq $repository -and
                (([string]$manifest.issue.body) -replace '\s+', ' ') -ceq $wanted) {
                # A run that Builder's own clock cut off is continued by the next one.
                # Only the first few are free, so a card can never run for ever.
                if (Test-Path -LiteralPath (Join-Path $directory.FullName 'time-limit.log') -PathType Leaf) {
                    $timeLimited++
                    if ($timeLimited -le (Get-WorkflowNumber -Name 'freeContinuations' -Default 2)) { continue }
                }
                $count++
            }
        } catch { continue }
    }
    return $count
}

# The card without its "## Hint" section. A hint helps with the work that is
# already there, so it must not make Builder throw that work away.
function Get-ComparableBody {
    param([AllowEmptyString()] [string] $Body)
    $withoutHint = ($Body -replace "`r`n", "`n") -replace '(?ms)^##[ \t]+Hint[ \t]*\n.*?(?=^##[ \t]|\z)', ''
    return ($withoutHint -replace '\s+', ' ').Trim()
}

# The newest earlier run of the same card text whose edits are still on disk.
# Changing the card text starts from a clean copy, because the task is a new one.
function Get-EarlierWork {
    param(
        [Parameter(Mandatory)] [int] $Number,
        [AllowEmptyString()] [string] $Body,
        [Parameter(Mandatory)] [string] $RunId,
        [Parameter(Mandatory)] [string] $PatchPath
    )

    $wanted = Get-ComparableBody -Body $Body
    $repository = '{0}/{1}' -f $repositoryConfig.owner, $repositoryConfig.name
    $findings = [System.Collections.Generic.List[string]]::new()
    $work = $null
    foreach ($directory in Get-ChildItem -LiteralPath $logRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending) {
        if ($directory.Name -eq $RunId) { continue }
        $manifestPath = Join-Path $directory.FullName 'manifest.json'
        $worktreePath = Join-Path $directory.FullName 'worktree.json'
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf) -or -not (Test-Path -LiteralPath $worktreePath -PathType Leaf)) { continue }
        try {
            $manifest = Read-JsonFile -Path $manifestPath
            if ([int]$manifest.issue.number -ne $Number -or [string]$manifest.repository.name -ne $repository -or
                (Get-ComparableBody -Body ([string]$manifest.issue.body)) -cne $wanted) { continue }

            # Collect the findings of all attempts, but take the code of the newest one only.
            foreach ($reviewPath in Get-ChildItem -LiteralPath $directory.FullName -Directory -Filter 'iteration-*' | Sort-Object Name | ForEach-Object { Join-Path $_.FullName 'review.json' }) {
                if (-not (Test-Path -LiteralPath $reviewPath -PathType Leaf)) { continue }
                foreach ($finding in @((Read-JsonFile -Path $reviewPath).findings)) {
                    if ($finding.id -in @('GATES', 'REVIEW-JSON') -or $finding.severity -notin @('blocker', 'high', 'medium')) { continue }
                    $findings.Add("- $($finding.title): $(Get-ShortText -Text ([string]$finding.explanation) -MaxChars 500)")
                }
            }

            if ($null -ne $work) { continue }
            # A run that was cut off with a bundle still holds the code of all its cards.
            if ((Test-Path -LiteralPath (Join-Path $directory.FullName 'bundle.json') -PathType Leaf) -and
                -not (Test-Path -LiteralPath (Join-Path $directory.FullName 'bundle-split.json') -PathType Leaf)) { continue }
            $path = [string](Read-JsonFile -Path $worktreePath).Path
            if (-not (Test-Path -LiteralPath $path -PathType Container)) { continue }
            [void](Invoke-Git -WorkingDirectory $path -Arguments @('add', '--intent-to-add', '--all'))
            # Git writes the file itself, so pictures and line endings survive.
            [void](Invoke-Git -WorkingDirectory $path -Arguments @('diff', '--binary', '--full-index', "--output=$PatchPath", [string]$manifest.repository.baseSha))
            if (-not (Test-Path -LiteralPath $PatchPath -PathType Leaf) -or (Get-Item -LiteralPath $PatchPath).Length -eq 0) { continue }
            $next = Get-NextStep -RunDirectory $directory.FullName
            $work = [pscustomobject]@{ RunId = $directory.Name; ReadyForReview = $next.ReadyForReview; Feedback = $next.Feedback; Findings = '' }
        } catch {
            Write-Warning "The earlier run $($directory.Name) could not be read: $($_.Exception.Message)"
        }
    }
    if ($null -eq $work -and $findings.Count -eq 0) { return $null }
    if ($null -eq $work) { $work = [pscustomobject]@{ RunId = ''; ReadyForReview = $false; Feedback = ''; Findings = '' } }
    $work.Findings = Get-ShortText -Text (($findings | Select-Object -Unique) -join "`n") -MaxChars 12000
    return $work
}

# What the last pass of a run left to do: a review, or the feedback to work on.
function Get-NextStep {
    param([Parameter(Mandatory)] [string] $RunDirectory)

    $passes = @(foreach ($iteration in Get-ChildItem -LiteralPath $RunDirectory -Directory -Filter 'iteration-*' | Sort-Object Name) {
        $iteration
        Get-ChildItem -LiteralPath $iteration.FullName -Directory -Filter 'repair-*' | Sort-Object Name
    })
    if ($passes.Count -eq 0) {
        # That run stopped before its first pass. It had only carried work over.
        $carriedPath = Join-Path $RunDirectory 'earlier-work.json'
        if (Test-Path -LiteralPath $carriedPath -PathType Leaf) { return Read-JsonFile -Path $carriedPath }
        return [pscustomobject]@{ ReadyForReview = $false; Feedback = '' }
    }
    $last = $passes[-1]
    $iterationDirectory = if ($last.Name -like 'repair-*') { $last.Parent.FullName } else { $last.FullName }
    $validationPath = Join-Path $last.FullName 'validation.json'
    if (Test-Path -LiteralPath $validationPath -PathType Leaf) {
        $validation = Read-JsonFile -Path $validationPath
        if (-not $validation.allPassed) {
            return [pscustomobject]@{ ReadyForReview = $false; Feedback = New-GateFeedback -Validation $validation }
        }
        $reviewPath = Join-Path $iterationDirectory 'review.json'
        if (-not (Test-Path -LiteralPath $reviewPath -PathType Leaf)) { return [pscustomobject]@{ ReadyForReview = $true; Feedback = '' } }
        $latePath = Join-Path $iterationDirectory 'validation-after-review.json'
        if (Test-Path -LiteralPath $latePath -PathType Leaf) {
            $late = Read-JsonFile -Path $latePath
            if (-not $late.allPassed) { return [pscustomobject]@{ ReadyForReview = $false; Feedback = New-GateFeedback -Validation $late } }
        }
        $review = Read-JsonFile -Path $reviewPath
        # Approved, but cut off before the slow checks were over.
        if ((Test-ReviewDecision -Review $review -Validation $validation).Approved) { return [pscustomobject]@{ ReadyForReview = $true; Feedback = '' } }
        return [pscustomobject]@{ ReadyForReview = $false; Feedback = New-ReviewFeedback -Review $review }
    }
    # The implementer was cut off. Give it the same feedback again.
    $feedback = ''
    $promptPath = Join-Path $last.FullName 'implementer-prompt.md'
    if (Test-Path -LiteralPath $promptPath -PathType Leaf) {
        $match = [regex]::Match((Get-Content -Raw -LiteralPath $promptPath), '(?s)=== FEEDBACK ON YOUR PREVIOUS PASS ===\r?\n(.*?)\r?\n=== REPOSITORY RULES ===')
        if ($match.Success) { $feedback = $match.Groups[1].Value.Trim() }
    }
    if ($feedback.StartsWith('This is the first pass.')) { $feedback = '' }
    return [pscustomobject]@{ ReadyForReview = $false; Feedback = ("The last pass was cut off while it was working. Finish every step of the card.`n" + $feedback).Trim() }
}

# Tells the implementer what the reviewer wants changed.
function New-ReviewFeedback {
    param([Parameter(Mandatory)] $Review)
    return "The checks so far PASS. A reviewer asked for the changes below. Your earlier edits are still in the worktree. Fix every blocker, high and medium finding and keep everything else as it is.`n" + ($Review | ConvertTo-Json -Depth 20)
}

# Puts the edits of an earlier run on top of the current base. Returns false and
# leaves a clean copy when they no longer fit.
# With -KeepConflicts, up to three files that both sides changed stay as they are, with the marks
# of Git in them. Their names are in $script:ConflictFiles, for the implementer.
function Restore-EarlierWork {
    param([Parameter(Mandatory)] [string] $WorktreePath, [Parameter(Mandatory)] [string] $BaseSha, [Parameter(Mandatory)] [string] $PatchPath, [switch] $KeepConflicts)

    $script:ConflictFiles = @()
    $applied = Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('apply', '--3way', '--whitespace=nowarn', $PatchPath) -AllowFailure
    if ($applied.ExitCode -eq 0) {
        [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('reset', '--quiet'))
        [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('add', '--intent-to-add', '--all'))
        return $true
    }
    if ($KeepConflicts) {
        $both = @((Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('diff', '--name-only', '--diff-filter=U')).StdOut -split '\r?\n' | Where-Object { $_ })
        if ($both.Count -in 1..3) {
            $script:ConflictFiles = $both
            [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('reset', '--quiet'))
            [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('add', '--intent-to-add', '--all'))
            return $true
        }
    }
    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('reset', '--hard', '--quiet', $BaseSha))
    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('clean', '-d', '--force', '--quiet'))
    return $false
}

# Finished code in the card: the diff blocks under "## Finished code". Whoever wrote the card has
# tried this code already, so no model has to type it again. Returns '' when there is none.
function Get-CardPatch {
    param([AllowEmptyString()] [string] $Body)

    $section = [regex]::Match($Body.Replace("`r`n", "`n"), '(?ms)^##[ \t]+Finished code[ \t]*$(.*?)(?=^##[ \t]|\z)')
    $blocks = @([regex]::Matches($section.Groups[1].Value, '(?ms)^(`{3,})diff[ \t]*\n(.*?)^\1[ \t]*$') | ForEach-Object { $_.Groups[2].Value })
    return ($blocks -join '')
}

# ------------------------------------------------------------------------------
# Bundles: several cards with finished code in one run
# ------------------------------------------------------------------------------

# Has this card been in a bundle that failed? Then it runs alone, until its text changes.
function Test-MustRunAlone {
    param([Parameter(Mandatory)] [int] $Number, [AllowEmptyString()] [string] $Body)
    $wanted = Get-ComparableBody -Body $Body
    foreach ($path in Get-ChildItem -Path (Join-Path $logRoot '*\bundle-split.json') -File -ErrorAction SilentlyContinue) {
        foreach ($card in @((Read-JsonFile -Path $path.FullName).cards)) {
            if ([int]$card.number -eq $Number -and (Get-ComparableBody -Body ([string]$card.body)) -ceq $wanted) { return $true }
        }
    }
    return $false
}

# Puts one more patch on top of the work. Returns false and changes nothing when it does not
# fit, or when the reviewer could no longer see the whole difference.
function Add-PatchOnTop {
    param([Parameter(Mandatory)] [string] $WorktreePath, [Parameter(Mandatory)] [string] $BaseSha, [Parameter(Mandatory)] [string] $PatchPath)

    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('add', '--all'))
    $before = (Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('write-tree')).StdOut.Trim()
    $applied = Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('apply', '--3way', '--whitespace=nowarn', $PatchPath) -AllowFailure
    $fits = $applied.ExitCode -eq 0
    if ($fits) {
        $diff = (Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('diff', '--cached', '--no-ext-diff', '--unified=20', $BaseSha)).StdOut
        $fits = [Text.Encoding]::UTF8.GetByteCount($diff) -le [int](Get-OptionalProperty -Object $contextConfig -Name 'maxDiffBytes' -Default 180000)
    }
    if (-not $fits) { [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('read-tree', '--reset', '-u', $before)) }
    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('reset', '--quiet'))
    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('add', '--intent-to-add', '--all'))
    return $fits
}

# Looks for more cards with finished code that fit on top of the first one, and claims them.
# They share its checks, pictures, review and pull request. Every card keeps its old status in
# bundle.json, so that it can go back to its place when the bundle fails.
function Add-BundleCards {
    param(
        [Parameter(Mandatory)] [int] $First,
        [Parameter(Mandatory)] [string] $WorktreePath,
        [Parameter(Mandatory)] [string] $BaseSha,
        [Parameter(Mandatory)] [string] $RunDirectory,
        [bool] $Pictures
    )

    $most = (Get-WorkflowNumber -Name 'cardsPerBundle' -Default 1) - 1
    $cards = [System.Collections.Generic.List[object]]::new()
    if ($most -lt 1) { return }
    $repository = '{0}/{1}' -f $repositoryConfig.owner, $repositoryConfig.name
    $items = @(Get-ProjectItems | Where-Object { $_.content.type -eq 'Issue' -and $_.content.repository -eq $repository })
    $done = @($First) + @(foreach ($item in $items) {
        if ((Get-ProjectQueueValue -Item $item) -eq 'Done' -and $item.content.state -eq 'CLOSED') { $item.content.number }
    })
    $ready = [string]$githubConfig.readyStatus
    foreach ($item in $items) {
        if ($cards.Count -ge $most) { break }
        $status = Get-ProjectQueueValue -Item $item
        if ($status -ne $ready -and -not ($ReleasePlanned -and $status -eq 'Backlog')) { continue }
        $number = [int]$item.content.number
        if ($number -eq $First -or -not (Get-CardPatch -Body ([string]$item.content.body))) { continue }
        # Read the card once more: its text may have changed in the meantime.
        $issue = Get-TaskIssue -Number $number
        $body = [string]$issue.body
        $patch = Get-CardPatch -Body $body
        if (-not $patch -or $issue.state -ne 'OPEN' -or -not (Test-TaskIssueEligible -Body $body)) { continue }
        if (@($issue.labels | Where-Object { $_.name -eq 'agent-planned' }).Count -eq 0) { continue }
        if ($status -ne $ready -and -not (Test-PlannedPrerequisites -Body $body -Number $number -Done $done)) { continue }
        # A card that needs pictures cannot join a run that takes none.
        if (-not $Pictures -and $body -match '(?im)^##[ \t]+visual check') { continue }
        # A card with a history needs a run of its own.
        if ((Get-AttemptCount -Number $number -Body $body) -gt 0 -or (Test-MustRunAlone -Number $number -Body $body)) { continue }
        $patchPath = Join-Path $RunDirectory "card-$number.patch"
        Write-TextFile -Path $patchPath -Content $patch
        if (-not (Add-PatchOnTop -WorktreePath $WorktreePath -BaseSha $BaseSha -PatchPath $patchPath)) { continue }
        $cards.Add([pscustomobject]@{ number = $number; title = [string]$issue.title; body = $body; status = $status })
        Write-JsonFile -Path (Join-Path $RunDirectory 'bundle.json') -Value ([ordered]@{ first = $First; cards = @($cards) })
        Set-ProjectStatus -Number $number -Status ([string]$githubConfig.workingStatus)
        $done += $number
        Write-Host "Card #$number joins this run: $($issue.title)"
    }
    return $cards
}

# Puts the cards of a bundle back in the place they had.
function Restore-BundleCards {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Cards)
    foreach ($card in $Cards) { Set-ProjectStatus -Number ([int]$card.number) -Status ([string]$card.status) }
}

# A bundle failed: leaves only the code of the first card, and remembers that all its cards
# must run alone from now on. Then a failure shows which card causes it.
function Split-Bundle {
    param(
        [Parameter(Mandatory)] $FirstIssue,
        [Parameter(Mandatory)] [object[]] $Cards,
        [Parameter(Mandatory)] [string] $WorktreePath,
        [Parameter(Mandatory)] [string] $BaseSha,
        [Parameter(Mandatory)] [string] $RunDirectory
    )
    $all = @([ordered]@{ number = [int]$FirstIssue.number; body = [string]$FirstIssue.body }) + @($Cards | ForEach-Object { [ordered]@{ number = $_.number; body = $_.body } })
    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('reset', '--hard', '--quiet', $BaseSha))
    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('clean', '-d', '--force', '--quiet'))
    if (-not (Restore-EarlierWork -WorktreePath $WorktreePath -BaseSha $BaseSha -PatchPath (Join-Path $RunDirectory 'card.patch'))) { throw 'The code of the first card could not be put back after the bundle failed.' }
    Write-JsonFile -Path (Join-Path $RunDirectory 'bundle-split.json') -Value ([ordered]@{ cards = $all })
    Restore-BundleCards -Cards $Cards
    Write-Host "The bundle did not pass. Card #$($FirstIssue.number) goes on alone, and the other cards went back to their place."
}

# What the implementer hears at the start of a run: a clean start, or what an earlier attempt
# left behind and what its reviewers found.
function New-FirstFeedback {
    param([AllowNull()] $Work, [bool] $Applied)

    if ($null -eq $Work) { return 'This is the first pass. The worktree is a clean copy of the base branch.' }
    $text = [System.Text.StringBuilder]::new()
    if ($Applied) {
        [void]$text.AppendLine('An earlier attempt at this card did not finish. Its edits are in the worktree. Continue from them and keep what is right. If a part is wrong at its root, replace that part.')
        if ($Work.Feedback) { [void]$text.AppendLine($Work.Feedback) }
    } else {
        [void]$text.AppendLine('An earlier attempt at this card did not finish. The worktree is a clean copy of the base branch, without its edits.')
    }
    if ($Work.Findings) {
        [void]$text.AppendLine("`nReviewers found these mistakes in earlier attempts. Some may be fixed already. Make sure that none of them is in your result:")
        [void]$text.AppendLine($Work.Findings)
    }
    return $text.ToString().Trim()
}

# After a failed attempt: back into the queue, or Blocked when all attempts are used.
# Returns a sentence for the log and the comment. Without -AutoMerge nobody expects Builder
# to go on by itself, so then the card is always Blocked.
function Set-RetryOrBlocked {
    param([Parameter(Mandatory)] [int] $Number, [AllowEmptyString()] [string] $Body)

    $attempts = Get-AttemptCount -Number $Number -Body $Body
    $retry = $AutoMerge -and $attempts -gt 0 -and $attempts -lt (Get-WorkflowNumber -Name 'maxAttempts' -Default 2)
    $status = if ($retry) { [string]$githubConfig.readyStatus } else { [string]$githubConfig.blockedStatus }
    Set-ProjectStatus -Number $Number -Status $status
    return $(if ($retry) { "Attempt $attempts failed. Builder will try again and continue from this work." } else { "Attempt $attempts failed. The card is Blocked. Edit the card text to give it fresh attempts." })
}

# ------------------------------------------------------------------------------
# Calling the model
# ------------------------------------------------------------------------------

# A "Model: gpt-6.2-sol" line in the issue body picks the model for that card.
# Only models listed in model.cardModels are accepted.
function Get-CardModel {
    param([AllowEmptyString()] [string] $Body)

    $match = [regex]::Match($Body, '(?im)^Model:[ \t]*([A-Za-z0-9._-]+)[ \t]*\r?$')
    if (-not $match.Success) { return '' }
    $name = $match.Groups[1].Value
    $allowed = @(Get-OptionalProperty -Object $modelConfig -Name 'cardModels' -Default @())
    if ($name -in $allowed) { return $name }
    Write-Warning "The card asks for model '$name', which is not in model.cardModels. The normal model is used."
    return ''
}

# The model for this call: the stronger one for the last attempt, else the one that the card
# asks for, else the normal one. Builder never switches to another model by itself.
function Get-ModelCandidates {
    $preferred = [string](Get-OptionalProperty -Object $modelConfig -Name 'preferred')
    if ([string]::IsNullOrWhiteSpace($preferred)) { throw 'Shared settings must contain model.preferred.' }
    # Optional: a stronger, dearer model for the last attempt at a card.
    $escalated = [string](Get-OptionalProperty -Object $modelConfig -Name 'escalated' -Default '')
    if ($script:UseEscalatedModel -and -not [string]::IsNullOrWhiteSpace($escalated)) { return @($escalated) }
    if (-not [string]::IsNullOrWhiteSpace($script:CardModel)) { return @($script:CardModel) }
    return @($preferred)
}

# Calls the AI model through the Codex CLI. The implementer may write in the private copy
# (workspace-write), the reviewer may only read. The answer must follow a JSON schema.
function Invoke-Codex {
    param(
        [Parameter(Mandatory)] [string] $Role,
        [Parameter(Mandatory)] [string] $Prompt,
        [Parameter(Mandatory)] [string] $WorktreePath,
        [Parameter(Mandatory)] [string] $RunDirectory,
        [Parameter(Mandatory)] [string] $IterationDirectory,
        [Parameter(Mandatory)] [string] $SchemaPath,
        [ValidateSet('read-only', 'workspace-write')]
        [string] $Sandbox,
        [AllowEmptyCollection()] [string[]] $Images = @(),
        [int] $TimeoutSeconds = 900
    )

    $effort = [string](Get-OptionalProperty -Object $modelConfig -Name 'reasoningEffort' -Default 'high')
    $attempt = 0
    foreach ($model in Get-ModelCandidates) {
        $attempt++
        $lastMessagePath = Join-Path $IterationDirectory "$Role-$attempt.last-message.json"
        $stdoutPath = Join-Path $IterationDirectory "$Role-$attempt.stdout.jsonl"
        $stderrPath = Join-Path $IterationDirectory "$Role-$attempt.stderr.log"
        # Images go first, so the next option ends the image list.
        $imageArguments = @(foreach ($image in $Images) { '--image'; $image })
        $arguments = @('exec') + $imageArguments + @(
            '--ephemeral', '--json', '--color', 'never',
            '--model', $model,
            '-c', ('model_reasoning_effort="{0}"' -f $effort),
            '--sandbox', $Sandbox,
            '--cd', $WorktreePath,
            '--output-schema', $SchemaPath,
            '--output-last-message', $lastMessagePath,
            '-'
        )
        $started = Get-Date
        $remainingSeconds = [int][Math]::Floor(($batchDeadline - [datetime]::UtcNow).TotalSeconds)
        if ($remainingSeconds -lt 1) { throw 'The worker batch deadline was reached.' }
        Write-Host "Running Codex $Role with $model ($effort)."
        try {
            $result = Invoke-ProcessCapture -FilePath 'codex' -Arguments $arguments -WorkingDirectory $WorktreePath -InputText $Prompt -TimeoutSeconds ([Math]::Min($TimeoutSeconds, $remainingSeconds))
        } catch {
            # Builder's own clock cut the model off, not the limit for one call.
            if ($_.Exception.Message -match 'timed out' -and $remainingSeconds -lt $TimeoutSeconds) { throw 'The worker batch deadline was reached.' }
            throw
        }
        Write-TextFile -Path $stdoutPath -Content $result.StdOut
        Write-TextFile -Path $stderrPath -Content $result.StdErr
        $combined = ($result.StdOut + "`n" + $result.StdErr).Trim()
        if ($result.ExitCode -eq 0 -and (Test-Path -LiteralPath $lastMessagePath -PathType Leaf)) {
            $raw = Get-Content -Raw -LiteralPath $lastMessagePath
            return [pscustomobject]@{
                Role = $Role
                Model = $model
                ReasoningEffort = $effort
                Attempt = $attempt
                StartedUtc = $started.ToUniversalTime().ToString('o')
                CompletedUtc = (Get-Date).ToUniversalTime().ToString('o')
                Raw = $raw
                LastMessagePath = $lastMessagePath
                ExitCode = $result.ExitCode
            }
        }
        $limitMessage = Get-UsageLimitMessage -StdOut $result.StdOut
        if ($limitMessage) {
            $limitEnd = Get-UsageLimitEnd -Message $limitMessage
            Write-TextFile -Path (Join-Path $RunDirectory 'usage-limit.log') -Content $limitMessage
            Write-TextFile -Path (Get-UsageLimitPath) -Content ([datetimeoffset]$limitEnd).ToString('o')
            throw "The Codex usage limit was reached. Builder waits until $($limitEnd.ToString('yyyy-MM-dd HH:mm'))."
        }
        throw "Codex $Role failed using $model with exit code $($result.ExitCode).`n$(Get-ShortText $combined 16000)"
    }
    throw "No usable Codex model was configured for role '$Role'."
}

# Calls a Claude model as the reviewer, through the Claude Code CLI. A reviewer from another
# company does not share the blind spots of the model that wrote the code. It gets no tools and
# starts in an empty folder, so it can only read the prompt and the pictures. Returns $null when
# Claude gives no usable answer; then the normal model reviews.
function Invoke-ClaudeReviewer {
    param(
        [Parameter(Mandatory)] [string] $Model,
        [Parameter(Mandatory)] [string] $Prompt,
        [Parameter(Mandatory)] [string] $RunDirectory,
        [Parameter(Mandatory)] [string] $IterationDirectory,
        [Parameter(Mandatory)] [string] $SchemaPath,
        [AllowEmptyCollection()] [string[]] $Images = @(),
        [int] $TimeoutSeconds = 600
    )

    $effort = [string](Get-OptionalProperty -Object $modelConfig -Name 'reviewerEffort' -Default 'high')
    $remainingSeconds = [int][Math]::Floor(($batchDeadline - [datetime]::UtcNow).TotalSeconds)
    if ($remainingSeconds -lt 1) { throw 'The worker batch deadline was reached.' }
    $started = Get-Date
    Write-Host "Running Claude reviewer with $Model ($effort)."
    try {
        # The first pictures are from before the change, the rest from after it.
        $content = @(foreach ($image in $Images) {
            $when = if ((Split-Path -Leaf (Split-Path -Parent $image)) -eq 'baseline') { 'BEFORE' } else { 'AFTER' }
            @{ type = 'text'; text = "$when $(Split-Path -Leaf $image)" }
            @{ type = 'image'; source = @{ type = 'base64'; media_type = 'image/png'; data = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($image)) } }
        }) + @{ type = 'text'; text = $Prompt }
        $message = @{ type = 'user'; message = @{ role = 'user'; content = $content } } | ConvertTo-Json -Depth 10 -Compress
        $schema = Get-Content -Raw -LiteralPath $SchemaPath | ConvertFrom-Json
        $schema.PSObject.Properties.Remove('$schema')
        $emptyFolder = Join-Path $RunDirectory 'reviewer-folder'
        New-Item -ItemType Directory -Force -Path $emptyFolder | Out-Null
        $arguments = @(
            '--print', '--model', $Model, '--effort', $effort,
            '--tools', '', '--strict-mcp-config', '--setting-sources', '', '--disable-slash-commands',
            '--permission-prompts', 'none', '--no-session-persistence',
            '--system-prompt', 'You are an independent code reviewer. You cannot open files: judge the message and its pictures.',
            '--input-format', 'stream-json', '--output-format', 'stream-json', '--verbose',
            '--json-schema', ($schema | ConvertTo-Json -Depth 40 -Compress)
        )
        $result = Invoke-ProcessCapture -FilePath 'claude' -Arguments $arguments -WorkingDirectory $emptyFolder -InputText $message -TimeoutSeconds ([Math]::Min($TimeoutSeconds, $remainingSeconds))
        Write-TextFile -Path (Join-Path $IterationDirectory 'reviewer-claude.stdout.jsonl') -Content $result.StdOut
        Write-TextFile -Path (Join-Path $IterationDirectory 'reviewer-claude.stderr.log') -Content $result.StdErr
        # Every line is an event. The one of type "result" holds the review.
        $answer = $null
        foreach ($line in $result.StdOut -split '\r?\n' | Where-Object { $_ -match '"type":\s*"result"' }) {
            $message = $line | ConvertFrom-Json
            if ([string](Get-OptionalProperty -Object $message -Name 'type') -eq 'result') { $answer = $message }
        }
        if ($null -eq $answer) { throw "No result, exit code $($result.ExitCode). $(Get-ShortText ($result.StdErr + $result.StdOut) 1000)" }
        $review = Get-OptionalProperty -Object $answer -Name 'structured_output'
        if ([bool](Get-OptionalProperty -Object $answer -Name 'is_error' -Default $false) -or $null -eq $review) {
            throw "No review in the answer: $(Get-ShortText ([string](Get-OptionalProperty -Object $answer -Name 'result' -Default '')) 1000)"
        }
        $lastMessagePath = Join-Path $IterationDirectory 'reviewer-claude.last-message.json'
        $raw = $review | ConvertTo-Json -Depth 40
        Write-TextFile -Path $lastMessagePath -Content $raw
        return [pscustomobject]@{
            Role = 'reviewer'
            Model = $Model
            ReasoningEffort = $effort
            Attempt = 1
            StartedUtc = $started.ToUniversalTime().ToString('o')
            CompletedUtc = (Get-Date).ToUniversalTime().ToString('o')
            Raw = $raw
            LastMessagePath = $lastMessagePath
            ExitCode = $result.ExitCode
        }
    } catch {
        # Builder's own clock cut the call off. The next start reviews this work.
        if ($_.Exception.Message -match 'timed out' -and $remainingSeconds -lt $TimeoutSeconds) { throw 'The worker batch deadline was reached.' }
        Write-TextFile -Path (Join-Path $IterationDirectory 'reviewer-claude-error.log') -Content $_.Exception.ToString()
        Write-Warning "Claude gave no review, so the normal model reviews. $(Get-ShortText $_.Exception.Message 300)"
        return $null
    }
}

# Turns the answer of the model into an object, or explains why that is not possible.
function Convert-StructuredResponse {
    param(
        [Parameter(Mandatory)] [string] $Raw,
        [Parameter(Mandatory)] [string] $Role
    )

    try { return ($Raw | ConvertFrom-Json) } catch {
        throw "Codex $Role did not return valid JSON. Raw response: $(Get-ShortText $Raw 8000)"
    }
}

# For C# projects: gives the implementer a way to compile in a few seconds.
function New-QuickCompile {
    # The sandbox of the implementer cannot read the NuGet settings, so 'dotnet build' fails there.
    # The compiler alone needs no NuGet. Write a script that calls it, with copies of the packages.
    # NonExistentFile makes MSBuild list the arguments also when everything is already built.
    # Returns the command for the implementer, or an empty text when this project cannot do it.
    param([Parameter(Mandatory)] [string] $WorktreePath)

    # The project turns this on with quickCompile.directory, a folder that Git ignores.
    $place = ([string](Get-OptionalProperty -Object (Get-OptionalProperty -Object $config -Name 'quickCompile') -Name 'directory' -Default '')).Replace('\', '/').Trim('/')
    if (-not $place) { return '' }
    try {
        if ($place -notmatch '^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$' -or $place -match '(^|/)\.\.(/|$)') { throw "quickCompile.directory '$place' is not a plain folder inside the project." }
        $projects = @(Get-ChildItem -LiteralPath $WorktreePath -Filter '*.csproj' -File)
        if ($projects.Count -ne 1) { throw "It needs exactly one .csproj file in the root of the project, and found $($projects.Count)." }
        if ((Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('check-ignore', '-q', $place) -AllowFailure).ExitCode -ne 0) { throw "Git does not ignore $place." }
        $asked = Invoke-ProcessCapture -FilePath 'dotnet' -WorkingDirectory $WorktreePath -TimeoutSeconds 120 -Arguments @(
            'msbuild', $projects[0].FullName, '-nologo', '-t:Compile', '-p:ProvideCommandLineArgs=true',
            '-p:SkipCompilerExecution=true', '-p:DesignTimeBuild=true', '-p:NonExistentFile=always-compile', '-getItem:CscCommandLineArgs', '-getProperty:RoslynTargetsPath')
        if ($asked.ExitCode -ne 0) { throw "msbuild gave exit code $($asked.ExitCode). $(Get-ShortText $asked.StdOut 500)" }
        $answer = $asked.StdOut | ConvertFrom-Json
        $compiler = Join-Path $answer.Properties.RoslynTargetsPath 'bincore\csc.dll'
        if (-not (Test-Path -LiteralPath $compiler)) { throw "No compiler at $compiler." }

        $folder = Join-Path $WorktreePath $place.Replace('/', '\')
        $library = Join-Path $folder 'lib'
        New-Item -ItemType Directory -Force -Path $library | Out-Null
        $sources = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $lines = [System.Collections.Generic.List[string]]::new()
        foreach ($argument in @($answer.Items.CscCommandLineArgs | ForEach-Object { [string]$_.Identity })) {
            if ($argument -match '^/(out|refout|debug)[:+]') { continue }
            if ($argument -match '^/(reference|analyzer):"?(.+?)"?$' -and $Matches[2] -like '*\.nuget\*') {
                $kind = $Matches[1]
                $copy = Join-Path $library (Split-Path -Leaf $Matches[2])
                Copy-Item -LiteralPath $Matches[2] -Destination $copy -Force
                $lines.Add("/${kind}:`"$copy`"")
                continue
            }
            if ($argument -notmatch '^/' -and $argument -like '*.cs') {
                $relative = [System.IO.Path]::GetRelativePath($WorktreePath, [System.IO.Path]::Combine($WorktreePath, $argument.Trim('"')))
                if ($relative -match '^(\.[^\\]+|obj)\\') { $lines.Add("`"$(Join-Path $WorktreePath $relative)`"") }
                # A pattern also finds the files that the implementer adds.
                elseif ($relative.Contains('\')) { [void]$sources.Add("/recurse:$($relative.Split('\')[0])\*.cs") }
                else { [void]$sources.Add('*.cs') }
                continue
            }
            $lines.Add($argument)
        }
        if ($sources.Count -eq 0) { throw 'No source files were found.' }
        $lines.Add("/out:`"$(Join-Path $folder 'out.dll')`"")
        $lines.AddRange([string[]]@($sources))
        Write-TextFile -Path (Join-Path $folder 'compile.rsp') -Content ($lines -join "`n")
        Write-TextFile -Path (Join-Path $folder 'compile.ps1') -Content (@'
Set-Location (Join-Path $PSScriptRoot 'ROOT')
$lines = & dotnet 'COMPILER' '@PLACE\compile.rsp'
$code = $LASTEXITCODE
$errors = @($lines | Where-Object { $_ -match '(: |^)error ' } | Sort-Object -Unique)
if ($errors.Count) { $errors; exit 1 }
if ($code -ne 0) { $lines | Select-Object -Last 20; exit 1 }
'COMPILES'
'@.Replace('COMPILER', $compiler.Replace("'", "''")).Replace('PLACE', $place.Replace('/', '\')).Replace('ROOT', (@($place -split '/' | ForEach-Object { '..' }) -join '\')))

        # Offer it only when it accepts the untouched code, or it would send the implementer after false errors.
        $command = "powershell -NoProfile -File $place/compile.ps1"
        $try = Invoke-ProcessCapture -FilePath 'powershell' -WorkingDirectory $WorktreePath -TimeoutSeconds 120 -Arguments @('-NoProfile', '-File', "$place/compile.ps1")
        if ($try.ExitCode -ne 0) { throw "The untouched code did not compile. $(Get-ShortText $try.StdOut 500)" }
        return $command
    } catch {
        Write-Warning "No quick compile for the implementer: $($_.Exception.Message)"
        return ''
    }
}

# Fills in the {{PLACES}} in a prompt from the prompts folder.
function New-Prompt {
    param(
        [Parameter(Mandatory)] [string] $TemplateName,
        [Parameter(Mandatory)] [hashtable] $Values
    )

    $templatePath = Join-Path $orchestratorRoot "prompts\$TemplateName"
    $prompt = Get-Content -Raw -LiteralPath $templatePath
    foreach ($key in $Values.Keys) {
        $prompt = $prompt.Replace("{{$key}}", [string]$Values[$key])
    }
    return $prompt
}

# The prompt for one writing pass.
function New-ImplementerPrompt {
    param([string] $WorktreePath, $Manifest, [int] $Iteration, [int] $MaxIterations, [string] $Feedback, [string] $QuickCompile)
    return New-Prompt -TemplateName 'implementer.md' -Values @{
        WORKTREE = $WorktreePath
        ITERATION = $Iteration
        MAX_ITERATIONS = $MaxIterations
        TASK_TITLE = [string]$Manifest.Data.issue.title
        TASK_BODY = [string]$Manifest.Data.issue.body
        SKILLS = $Manifest.Context
        FEEDBACK = $Feedback
        PROJECT_RULES = (@(Get-OptionalProperty -Object $config -Name 'implementerRules' -Default @() | ForEach-Object { "- $_" }) -join "`n")
        COMPILE = if ($QuickCompile) { "Command: $QuickCompile" } else { 'There is no compile command for this project.' }
    }
}

# Records a model call: which model, when, the prompt and the answer.
function Write-CodexRecord {
    param(
        [Parameter(Mandatory)] $Response,
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $PromptPath
    )

    $record = [ordered]@{
        role = $Response.Role
        model = $Response.Model
        reasoningEffort = $Response.ReasoningEffort
        attempt = $Response.Attempt
        startedUtc = $Response.StartedUtc
        completedUtc = $Response.CompletedUtc
        promptFile = $PromptPath
        responseFile = $Response.LastMessagePath
        response = $Response.Raw
    }
    Write-JsonFile -Path $Path -Value $record
}

# ------------------------------------------------------------------------------
# The decision, the pull request and the merge
# ------------------------------------------------------------------------------

# The decision about the work. It needs three things: the reviewer approves, all checks pass,
# and no finding is worse than low. An approval with a serious finding does not count.
function Test-ReviewDecision {
    param(
        [Parameter(Mandatory)] $Review,
        [Parameter(Mandatory)] $Validation
    )

    $blocking = @($Review.findings | Where-Object { $_.severity -in @('blocker', 'high', 'medium') })
    return [pscustomobject]@{
        Approved = ([string]$Review.verdict -eq 'approved' -and [bool]$Validation.allPassed -and $blocking.Count -eq 0)
        BlockingFindings = $blocking
    }
}

# A safety net: stops when the change contains files that often hold passwords or private data.
function Assert-NoSensitiveChangedPaths {
    param([Parameter(Mandatory)] [string] $WorktreePath)
    $status = (Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('status', '--porcelain')).StdOut
    $forbidden = @('(^|/)(\.env|\.env\.|secrets\.json)$', '(^|/)appsettings\.Development\.json$', '(^|/)data/(raw|derived|temp|recovery)(/|$)')
    foreach ($line in ($status -split "`r?`n" | Where-Object { $_ })) {
        $path = ($line -replace '^..\s+', '').Trim('"').Replace('\', '/')
        foreach ($pattern in $forbidden) {
            if ($path -match $pattern) { throw "Refusing handoff because a protected path changed: $path" }
        }
    }
}

# Commits the work, pushes the branch and opens the pull request. Returns its address.
function New-PullRequest {
    param(
        [Parameter(Mandatory)] [int] $Number,
        [Parameter(Mandatory)] [string] $WorktreePath,
        [Parameter(Mandatory)] [string] $Branch,
        [Parameter(Mandatory)] [string] $RunDirectory,
        [Parameter(Mandatory)] $Manifest,
        [Parameter(Mandatory)] $Validation,
        [Parameter(Mandatory)] $Review,
        [object[]] $Bundle = @()
    )

    Assert-NoSensitiveChangedPaths -WorktreePath $WorktreePath
    $changed = (Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('status', '--short')).StdOut.Trim()
    if ([string]::IsNullOrWhiteSpace($changed)) { throw 'The loop passed but produced no changes; refusing to create an empty pull request.' }
    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('add', '--all'))
    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('diff', '--cached', '--check'))
    $staged = (Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('diff', '--cached', '--name-only')).StdOut.Trim()
    if ([string]::IsNullOrWhiteSpace($staged)) { throw 'No safe staged changes were found; refusing to create a pull request.' }
    $title = "$([string]$Manifest.issue.title) (#$Number)"
    if ($Bundle.Count -gt 0) { $title = "Cards $((@($Number) + @($Bundle | ForEach-Object { $_.number }) | ForEach-Object { "#$_" }) -join ', '): $([string]$Manifest.issue.title) and more" }
    if ($title.Length -gt 72) { $title = $title.Substring(0, 72).Trim() }
    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('commit', '-m', $title))
    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('push', '--set-upstream', 'origin', $Branch))

    $owner = [string](Get-OptionalProperty -Object $repositoryConfig -Name 'owner')
    $repo = [string](Get-OptionalProperty -Object $repositoryConfig -Name 'name')
    $body = @"
$((@($Number) + @($Bundle | ForEach-Object { $_.number }) | ForEach-Object { "Closes #$_" }) -join "`n")

## Agent validation

- Model: $($script:ResolvedModel)
- Reasoning effort: $($modelConfig.reasoningEffort)
- Iterations: $($script:CompletedIterations)
- Deterministic gates: PASS
- Structured review: APPROVED

## Review summary

$([string]$Review.summary)

## Human review focus

$(if (@($Review.humanReviewFocus).Count -eq 0) { '- None recorded.' } else { (@($Review.humanReviewFocus) | ForEach-Object { "- $_" }) -join "`n" })

Run ID: $($Manifest.runId)
"@
    $bodyPath = Join-Path $RunDirectory 'pull-request-body.md'
    Write-TextFile -Path $bodyPath -Content $body
    $result = Invoke-Gh -WorkingDirectory $WorktreePath -Arguments @('pr', 'create', '--repo', "$owner/$repo", '--base', (Get-BaseBranch), '--head', $Branch, '--title', $title, '--body-file', $bodyPath, '--no-maintainer-edit')
    return $result.StdOut.Trim()
}

# Merges the pull request, but only the exact version that was checked, on the exact base it
# was checked with.
function Merge-VerifiedPullRequest {
    param(
        [Parameter(Mandatory)] [string] $PullRequest,
        [Parameter(Mandatory)] [string] $WorktreePath,
        [Parameter(Mandatory)] [string] $BaseSha
    )

    $branch = Get-BaseBranch
    $remote = [string](Get-OptionalProperty -Object $repositoryConfig -Name 'remote' -Default 'origin')
    $head = (Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('rev-parse', 'HEAD')).StdOut.Trim()
    $base = (Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('ls-remote', '--exit-code', $remote, "refs/heads/$branch")).StdOut.Trim()
    # Somebody else merged something in the meantime. The checks ran without that change.
    if (($base -split '\s+')[0] -ne $BaseSha) {
        throw "The $branch branch advanced after validation. Run a fresh verification against the new base."
    }
    [void](Invoke-Gh -WorkingDirectory $WorktreePath -Arguments @(
        'pr', 'merge', $PullRequest, '--merge', '--match-head-commit', $head
    ))
    $state = (Invoke-Gh -WorkingDirectory $WorktreePath -Arguments @(
        'pr', 'view', $PullRequest, '--json', 'state', '--jq', '.state'
    )).StdOut.Trim()
    if ($state -ne 'MERGED') { throw "GitHub reports pull request state '$state'." }

    # The work is on the base branch now. Delete the run's branch on GitHub, but only while
    # it still points at the merged commit. A failure here must not undo the result.
    $current = Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('rev-parse', '--abbrev-ref', 'HEAD') -AllowFailure
    $runBranch = $current.StdOut.Trim()
    if ($current.ExitCode -eq 0 -and $runBranch -and $runBranch -notin @('HEAD', $branch)) {
        $deleted = Invoke-Git -WorkingDirectory $WorktreePath -Arguments @(
            'push', "--force-with-lease=refs/heads/${runBranch}:$head", $remote, ":refs/heads/$runBranch"
        ) -AllowFailure
        if ($deleted.ExitCode -ne 0) { Write-Warning "The merged branch $runBranch could not be deleted on GitHub." }
    }
}

# ------------------------------------------------------------------------------
# Checking the setup
# ------------------------------------------------------------------------------

# Checks the whole setup before any work starts: programs, settings, board and checks. A
# mistake shows up here, and not halfway through a card.
function Invoke-Validation {
    foreach ($command in @('git', 'gh', 'pwsh', 'codex')) { Assert-CommandAvailable -Name $command }
    if ($null -ne (Get-OptionalProperty -Object $projectConfig -Name 'quickCompile')) { Assert-CommandAvailable -Name 'dotnet' }
    $solution = [string](Get-OptionalProperty -Object $repositoryConfig -Name 'solution' -Default '')
    $solutionPath = Join-Path $repositoryRoot $solution
    if ($solution -and -not (Test-Path -LiteralPath $solutionPath -PathType Leaf)) { throw "Configured solution file was not found: $solutionPath" }
    foreach ($path in @(
        (Join-Path $orchestratorRoot 'prompts\implementer.md'),
        (Join-Path $orchestratorRoot 'prompts\reviewer.md'),
        (Join-Path $orchestratorRoot 'schemas\implementer.schema.json'),
        (Join-Path $orchestratorRoot 'schemas\reviewer.schema.json')
    )) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Shared Builder file was not found: $path" }
    }

    $remote = [string](Get-OptionalProperty -Object $repositoryConfig -Name 'remote' -Default 'origin')
    # Does the project folder belong to the repository in the settings? Otherwise the work
    # would go to the wrong place.
    $remoteUrl = (Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('remote', 'get-url', $remote)).StdOut.Trim()
    $remoteName = $remoteUrl -replace '^(?:https?://[^/]+/|[^@]+@[^:]+:)', '' -replace '\.git$', ''
    $expectedName = '{0}/{1}' -f $repositoryConfig.owner, $repositoryConfig.name
    if ($remoteName -ne $expectedName) { throw "Git remote '$remote' points to '$remoteName', but .builder/config.json names '$expectedName'." }

    # An old version of Codex may not know all options that Builder needs.
    $help = (Invoke-ProcessCapture -FilePath 'codex' -Arguments @('exec', '--help') -WorkingDirectory $repositoryRoot).StdOut
    foreach ($required in @('--ephemeral', '--model', '--config', '--sandbox', '--cd', '--output-schema', '--output-last-message', '--json')) {
        if ($help -notmatch [regex]::Escape($required)) { throw "Installed codex exec help did not advertise required capability: $required" }
    }
    foreach ($gate in @((Get-OptionalProperty -Object $projectConfig -Name 'gates' -Default @()))) {
        $gateCommand = [string](Get-OptionalProperty -Object $gate -Name 'command')
        $gateName = [string](Get-OptionalProperty -Object $gate -Name 'name')
        if ([string]::IsNullOrWhiteSpace($gateCommand)) { throw 'Every configured gate needs a command.' }
        if ($gateName -notmatch '^[A-Za-z0-9_.-]+$') { throw "Gate name '$gateName' contains characters that are unsafe for log filenames." }
        Assert-CommandAvailable -Name $gateCommand
    }
    foreach ($relativePath in @((Get-OptionalProperty -Object $contextConfig -Name 'files' -Default @()))) {
        $contextPath = Join-Path $repositoryRoot ([string]$relativePath)
        if (-not (Test-Path -LiteralPath $contextPath -PathType Leaf)) { throw "Configured context file was not found: $relativePath" }
    }
    if ([string]::IsNullOrWhiteSpace([string]$modelConfig.preferred)) { throw 'Shared settings must contain model.preferred.' }
    if ([string]$modelConfig.reasoningEffort -notin @('none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max')) {
        throw "Unsupported model reasoning effort: $($modelConfig.reasoningEffort)"
    }
    $reviewerModel = [string](Get-OptionalProperty -Object $modelConfig -Name 'reviewer' -Default '')
    if ($reviewerModel) {
        if ($reviewerModel -notlike 'claude-*') { throw "model.reviewer must be a Claude model such as 'claude-haiku-5-5', or empty. It is '$reviewerModel'." }
        Assert-CommandAvailable -Name 'claude'
    }
    if ([int]$workflowConfig.maxIterations -lt 1) { throw 'workflow.maxIterations must be at least 1.' }
    if ([int]$workflowConfig.pollIntervalSeconds -lt 5) { throw 'workflow.pollIntervalSeconds must be at least 5 seconds.' }

    # Is GitHub logged in, and does the board have the status names from the settings?
    [void](Invoke-Gh -WorkingDirectory $repositoryRoot -Arguments @('auth', 'status'))
    $board = Read-Board
    $statusDefinition = $board.Field
    if ($null -eq (Get-OptionalProperty -Object $statusDefinition -Name 'options')) { throw "GitHub Project does not have the configured status field '$($githubConfig.statusField)'." }
    $statusOptions = @($statusDefinition.options | ForEach-Object { [string]$_.name })
    foreach ($status in @($githubConfig.readyStatus, $githubConfig.workingStatus, $githubConfig.blockedStatus)) {
        if ($status -notin $statusOptions) { throw "GitHub Project status '$status' is not an option in '$($githubConfig.statusField)'." }
    }
    if ($AutoMerge -and 'Done' -notin $statusOptions) {
        throw "Automatic merge requires a 'Done' option in '$($githubConfig.statusField)'."
    }
    if ($ReleasePlanned -and ('Backlog' -notin $statusOptions -or 'Done' -notin $statusOptions)) {
        throw "Planned work requires 'Backlog' and 'Done' options in '$($githubConfig.statusField)'."
    }
    $items = $board.Items
    Write-Output "Solution: $repositoryRoot"
    Write-Output "GitHub Project: $($githubConfig.owner)/$($githubConfig.number) ($($items.Count) items visible)"
    Write-Output "Codex: $((Invoke-ProcessCapture -FilePath 'codex' -Arguments @('--version') -WorkingDirectory $repositoryRoot).StdOut.Trim())"
    Write-Output "Model: $($modelConfig.preferred) ($($modelConfig.reasoningEffort))"
    Write-Output "Reviewer: $(if ($reviewerModel) { $reviewerModel } else { 'the same model, in a separate call' })"
    Write-Output "Last attempt: $(Get-OptionalProperty -Object $modelConfig -Name 'escalated' -Default ''); allowed in cards: $(@(Get-OptionalProperty -Object $modelConfig -Name 'cardModels' -Default @()) -join ', ')"
    Write-Output "Source checkout: $(if ([string]::IsNullOrWhiteSpace((Get-GitStatus))) { 'clean' } else { 'has local changes; worker will wait until clean' })"
}

# ------------------------------------------------------------------------------
# Choosing the next card
# ------------------------------------------------------------------------------

# Can this card be judged? It needs at least one open checkbox under its acceptance criteria.
function Test-TaskIssueEligible {
    param([Parameter(Mandatory)] [string] $Body)

    if (-not [bool](Get-OptionalProperty -Object $taskPolicyConfig -Name 'requireAcceptanceChecklist' -Default $true)) { return $true }
    $section = [regex]::Match($Body, '(?ims)^##[ \t]+acceptance criteria[ \t]*\r?\n(.*?)(?=^##[ \t]|\z)')
    if (-not $section.Success) { return $false }
    return $section.Groups[1].Value -match '(?m)^\s*[-*]\s+\[\s\]\s+'
}

# The first approved card that can be worked on, or $null.
function Get-NextReadyIssue {
    $readyStatus = [string](Get-OptionalProperty -Object $githubConfig -Name 'readyStatus')
    $expectedRepository = '{0}/{1}' -f $repositoryConfig.owner, $repositoryConfig.name
    foreach ($item in Get-ProjectItems) {
        if ((Get-ProjectQueueValue -Item $item) -ne $readyStatus) { continue }
        $content = Get-OptionalProperty -Object $item -Name 'content'
        if ($null -eq $content -or [string]$content.type -ne 'Issue') { continue }
        if ([string]$content.repository -ne $expectedRepository) { continue }
        if (-not (Test-TaskIssueEligible -Body ([string](Get-OptionalProperty -Object $content -Name 'body' -Default '')))) {
            Write-Host "Skipping #$($content.number): it needs an unchecked acceptance-criteria checklist item."
            continue
        }
        $issue = Get-TaskIssue -Number ([int]$content.number)
        if ([string]$issue.state -ne 'OPEN') { continue }
        if (-not (Test-TaskIssueEligible -Body ([string]$issue.body))) { continue }
        return $issue
    }
    return $null
}

# Are all prerequisites of a card done? Only lines like "- #12" count. A card without a list,
# or with anything else in it, never starts by itself.
function Test-PlannedPrerequisites {
    param([string] $Body, [int] $Number, [int[]] $Done)

    $section = [regex]::Match($Body, '(?ims)^##[ \t]+prerequisites[ \t]*\r?\n(.*?)(?=^##[ \t]|\z)')
    if (-not $section.Success) { return $false }
    # Every line must be a prerequisite that is done. One odd line stops the card.
    $lines = @($section.Groups[1].Value -split '\r?\n' | Where-Object { $_.Trim() })
    if ($lines.Count -eq 0) { return $false }
    foreach ($line in $lines) {
        if ($line -notmatch '^\s*-\s+#([1-9][0-9]{0,8})\s*$') { return $false }
        $dependency = [int]$Matches[1]
        if ($dependency -eq $Number -or $dependency -notin $Done) { return $false }
    }
    return $true
}

# Approves the next card from the backlog that is ready, and returns it. The card must have the
# label agent-planned, so that Builder never starts a card that you did not mean for it.
function Release-NextPlannedIssue {
    $repository = '{0}/{1}' -f $repositoryConfig.owner, $repositoryConfig.name
    $items = @(Get-ProjectItems | Where-Object {
        $content = Get-OptionalProperty -Object $_ -Name 'content'
        $null -ne $content -and $content.type -eq 'Issue' -and $content.repository -eq $repository
    })
    # A prerequisite counts only when its card is Done and its issue is closed.
    $done = @(foreach ($item in $items) {
        if ((Get-ProjectQueueValue -Item $item) -eq 'Done' -and $item.content.state -eq 'CLOSED') { $item.content.number }
    })
    foreach ($item in $items) {
        if ((Get-ProjectQueueValue -Item $item) -ne 'Backlog') { continue }
        $number = [int]$item.content.number
        if (-not (Test-PlannedPrerequisites -Body $item.content.body -Number $number -Done $done)) { continue }
        $issue = Get-TaskIssue -Number $number
        if ($issue.state -ne 'OPEN' -or -not (Test-TaskIssueEligible -Body $issue.body)) { continue }
        if (@($issue.labels | Where-Object { $_.name -eq 'agent-planned' }).Count -eq 0) { continue }
        if (-not (Test-PlannedPrerequisites -Body $issue.body -Number $number -Done $done)) { continue }
        # Look once more: you may have moved the card in the meantime.
        $current = Find-ProjectItemForIssue -Number $number
        if ($null -eq $current -or (Get-ProjectQueueValue -Item $current) -ne 'Backlog') { continue }
        Set-ProjectStatus -Number $number -Status ([string]$githubConfig.readyStatus)
        Write-Host "Approved issue #${number}: prerequisites are closed and Done."
        return $issue
    }
    return $null
}

# ------------------------------------------------------------------------------
# Drafts: writing the next card while this one is tested
# ------------------------------------------------------------------------------

# Was this run only a draft?
function Test-Draft {
    param([AllowEmptyString()] [string] $RunId)
    return $RunId -and (Test-Path -LiteralPath (Join-Path $logRoot "$RunId\draft.json") -PathType Leaf)
}

# The files in the "## Files" list of a card. Texts and lists that nearly every card extends,
# such as AGENTS.md, do not count: Git usually puts such changes together by itself. The same goes
# for a file with a note such as "(one line)", "(two lines)" or "(one property)" behind it.
function Get-CardFiles {
    param([AllowEmptyString()] [string] $Body)
    $section = [regex]::Match($Body, '(?ims)^##[ \t]+files[ \t]*\r?\n(.*?)(?=^##[ \t]|\z)')
    $list = $section.Groups[1].Value -replace '(?i)[A-Za-z0-9_./\\-]+[ \t]+\((one|two|three|a few) [a-z -]*(line|property|properties)[^)\r\n]*\)', ''
    return @([regex]::Matches($list, '[A-Za-z0-9_][A-Za-z0-9_./\\-]*\.[A-Za-z0-9]+') |
        ForEach-Object { $_.Value.Replace('\', '/').ToLowerInvariant() } | Where-Object { $_ -notmatch '\.(md|json)$' } | Select-Object -Unique)
}

# Is there any run of this card with its present text?
function Test-HasRun {
    param([Parameter(Mandatory)] [int] $Number, [AllowEmptyString()] [string] $Body)
    $wanted = Get-ComparableBody -Body $Body
    foreach ($path in Get-ChildItem -Path (Join-Path $logRoot '*\manifest.json') -File -ErrorAction SilentlyContinue) {
        try {
            $issue = (Read-JsonFile -Path $path.FullName).issue
            if ([int]$issue.number -eq $Number -and (Get-ComparableBody -Body ([string]$issue.body)) -ceq $wanted) { return $true }
        } catch { continue }
    }
    return $false
}

# The next card that can be written beside this one, or 0. It must be ready to start, name its
# files, and share no code file with this card or with the other cards that are being written.
# Only the first cards in the queue are looked at, three for the first draft and two more for each
# further one: a draft that waits long no longer fits the project.
function Get-DraftCandidate {
    param([Parameter(Mandatory)] $Beside, [AllowEmptyCollection()] [int[]] $Writing = @())

    $taken = @(Get-CardFiles -Body ([string]$Beside.body))
    if ($taken.Count -eq 0) { return 0 }
    foreach ($other in $Writing) { $taken += @(Get-CardFiles -Body ([string](Get-TaskIssue -Number $other).body)) }
    $most = 3 + 2 * $Writing.Count
    $repository = '{0}/{1}' -f $repositoryConfig.owner, $repositoryConfig.name
    $items = @(Get-ProjectItems | Where-Object {
        $content = Get-OptionalProperty -Object $_ -Name 'content'
        $null -ne $content -and $content.type -eq 'Issue' -and $content.repository -eq $repository
    })
    $done = @(foreach ($item in $items) {
        if ((Get-ProjectQueueValue -Item $item) -eq 'Done' -and $item.content.state -eq 'CLOSED') { $item.content.number }
    })
    $ready = [string]$githubConfig.readyStatus
    $looked = 0
    # Builder takes approved cards before planned ones, so the same order counts here.
    foreach ($status in @($ready) + @(if ($ReleasePlanned) { 'Backlog' })) {
        foreach ($item in $items) {
            if ((Get-ProjectQueueValue -Item $item) -ne $status) { continue }
            $number = [int]$item.content.number
            if ($number -eq [int]$Beside.number) { continue }
            if ($number -in $Writing) { $looked++; continue }
            if ($status -ne $ready -and -not (Test-PlannedPrerequisites -Body $item.content.body -Number $number -Done $done)) { continue }
            $issue = Get-TaskIssue -Number $number
            $body = [string]$issue.body
            if ($issue.state -ne 'OPEN' -or -not (Test-TaskIssueEligible -Body $body)) { continue }
            if ($status -ne $ready -and @($issue.labels | Where-Object { $_.name -eq 'agent-planned' }).Count -eq 0) { continue }
            $looked++
            $files = @(Get-CardFiles -Body $body)
            $free = $files.Count -gt 0 -and @($files | Where-Object { $_ -in $taken }).Count -eq 0
            # Finished code needs no writing, and a card with a run continues from that.
            if ($free -and -not (Get-CardPatch -Body $body) -and -not (Test-HasRun -Number $number -Body $body)) { return $number }
            if ($looked -ge $most) { return 0 }
        }
    }
    return 0
}

# Starts the drafts of the next cards, as many as workflow.draftsAtOnce says. Returns their processes.
function Start-Drafts {
    param([Parameter(Mandatory)] $Beside, [Parameter(Mandatory)] [string] $BaseSha)

    if (-not [bool](Get-OptionalProperty -Object $workflowConfig -Name 'writeAhead' -Default $false)) { return }
    $writing = @()
    foreach ($place in 1..(Get-WorkflowNumber -Name 'draftsAtOnce' -Default 1)) {
        $draft = Start-Draft -Beside $Beside -BaseSha $BaseSha -Writing $writing -Place $place
        if ($null -eq $draft) { return }
        $writing += [int]$draft.Number
        $draft.Process
    }
}

# Starts the draft of one card in a process of its own, or returns $null. A problem here
# never stops the card that is being built.
function Start-Draft {
    param([Parameter(Mandatory)] $Beside, [Parameter(Mandatory)] [string] $BaseSha, [AllowEmptyCollection()] [int[]] $Writing = @(), [int] $Place = 1)

    try {
        $number = Get-DraftCandidate -Beside $Beside -Writing $Writing
        if ($number -eq 0) { return $null }
        # Every process needs a log of its own: Windows does not let two write to one file.
        $log = if ($Place -eq 1) { 'draft' } else { "draft-$Place" }
        New-Item -ItemType Directory -Force -Path $logRoot | Out-Null
        $quote = { param($Text) '"' + $Text.TrimEnd('\') + '"' }
        $arguments = @('-NoProfile', '-NonInteractive', '-File', (& $quote $PSCommandPath), '-ProjectRoot', (& $quote $repositoryRoot), '-DraftCard', $number, '-DraftBase', $BaseSha)
        if ($DataFolder) { $arguments += @('-DataFolder', (& $quote $dataRoot)) }
        $process = Start-Process -FilePath 'pwsh' -ArgumentList $arguments -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $logRoot "$log.log") -RedirectStandardError (Join-Path $logRoot "$log-errors.log")
        [void]$process.Handle
        # The checks and the measurements of the first card go first. The model's own programs inherit this.
        try { $process.PriorityClass = 'BelowNormal' } catch { }
        Write-Host "Card #$number is written in the meantime. Its own checks come later."
        return [pscustomobject]@{ Number = $number; Process = $process }
    } catch {
        Write-Warning "No draft was started: $(Get-ShortText -Text $_.Exception.Message -MaxChars 500)"
        return $null
    }
}

# Waits until the draft is ready, so that no program is left behind when Builder stops.
function Wait-Draft {
    param([AllowNull()] $Process)
    if ($null -eq $Process) { return }
    try {
        if (-not $Process.HasExited) { Write-Host 'Waiting for the draft of the next card.' }
        $limit = (Get-WorkflowNumber -Name 'implementerTimeoutSeconds' -Default 1200) + 900
        if (-not $Process.WaitForExit($limit * 1000)) { $Process.Kill($true); Write-Warning 'The draft of the next card took too long and was stopped.' }
    } finally { $Process.Dispose() }
}

# Writes the first version of a card and stops: no checks, no review, no change on GitHub. The
# next run of the card finds it as earlier work and starts with the checks.
function Invoke-Draft {
    param([Parameter(Mandatory)] [int] $Number, [Parameter(Mandatory)] [string] $BaseSha)

    $runId = New-RunId
    $runDirectory = Join-Path $logRoot $runId
    New-Item -ItemType Directory -Force -Path $runDirectory | Out-Null
    Write-JsonFile -Path (Join-Path $runDirectory 'draft.json') -Value ([ordered]@{ issue = $Number })
    $final = [ordered]@{ status = 'draft'; runId = $runId; issue = $Number; error = '' }
    try {
        $issue = Get-TaskIssue -Number $Number
        $worktree = New-Worktree -RunId $runId -Title ([string]$issue.title) -BaseSha $BaseSha
        Write-JsonFile -Path (Join-Path $runDirectory 'worktree.json') -Value $worktree
        $script:config = Read-JsonFile -Path (Join-Path $worktree.Path '.builder\config.json')
        $script:contextConfig = Get-OptionalProperty -Object $script:config -Name 'context'
        $manifest = New-TaskManifest -RunId $runId -RunDirectory $runDirectory -Number $Number -WorktreePath $worktree.Path -BaseSha $BaseSha
        $script:CardModel = Get-CardModel -Body ([string]$manifest.Data.issue.body)
        # Without this step there is no compile command, but the model can still write.
        $quickCompile = if (Initialize-TestedCopy -WorktreePath $worktree.Path) { New-QuickCompile -WorktreePath $worktree.Path } else { '' }
        Reset-LineEndingNoise -WorktreePath $worktree.Path -BaseSha $BaseSha

        $folder = Join-Path $runDirectory 'draft'
        New-Item -ItemType Directory -Force -Path $folder | Out-Null
        $prompt = New-ImplementerPrompt -WorktreePath $worktree.Path -Manifest $manifest -Iteration 1 -MaxIterations (Get-WorkflowNumber -Name 'maxIterations' -Default 3) -Feedback (New-FirstFeedback -Work $null -Applied $false) -QuickCompile $quickCompile
        $promptPath = Join-Path $folder 'implementer-prompt.md'
        Write-TextFile -Path $promptPath -Content $prompt
        $work = [ordered]@{ RunId = $runId; ReadyForReview = $false; Feedback = 'The first pass was cut off while it was working. Finish every step of the card.'; Findings = '' }
        # Get-NextStep reads this file, also when the pass is cut off.
        Write-JsonFile -Path (Join-Path $runDirectory 'earlier-work.json') -Value $work
        $answer = Invoke-Codex -Role 'implementer' -Prompt $prompt -WorktreePath $worktree.Path -RunDirectory $runDirectory -IterationDirectory $folder -SchemaPath (Join-Path $orchestratorRoot 'schemas\implementer.schema.json') -Sandbox 'workspace-write' -TimeoutSeconds (Get-WorkflowNumber -Name 'implementerTimeoutSeconds' -Default 1200)
        Write-CodexRecord -Response $answer -Path (Join-Path $folder 'implementation.json') -PromptPath $promptPath
        [void](Reset-ProtectedPaths -WorktreePath $worktree.Path -BaseSha $BaseSha)
        Reset-LineEndingNoise -WorktreePath $worktree.Path -BaseSha $BaseSha
        $work.ReadyForReview = $true; $work.Feedback = ''
        Write-JsonFile -Path (Join-Path $runDirectory 'earlier-work.json') -Value $work
        Write-Host "The draft of card #$Number is ready: $runDirectory"
    } catch {
        $final.error = $_.Exception.Message
        Write-TextFile -Path (Join-Path $runDirectory 'error.log') -Content $_.Exception.ToString()
        Write-Host "The draft of card #$Number stopped: $(Get-ShortText -Text $_.Exception.Message -MaxChars 500)"
    }
    $final.completedUtc = (Get-Date).ToUniversalTime().ToString('o')
    Write-JsonFile -Path (Join-Path $runDirectory 'final.json') -Value $final
}

# ------------------------------------------------------------------------------
# One card from start to end
# ------------------------------------------------------------------------------

# Work that passed its checks still needs pictures and a review, and after that perhaps the slow checks.
# A run gets time for each of these once, also when the batch is nearly over. Without it, finished work was thrown away.
$script:timeToFinishGiven = @{}
function Add-TimeToFinish {
    param([string] $For = 'review')
    if ($script:timeToFinishGiven[$For]) { return }
    $needed = [datetime]::UtcNow.AddMinutes((Get-WorkflowNumber -Name 'minutesToFinish' -Default 20))
    if ($batchDeadline -ge $needed) { return }
    $script:timeToFinishGiven[$For] = $true
    $script:batchDeadline = $needed
    Write-Host $(if ($For -eq 'review') { 'All checks passed, so this run gets time to finish.' } else { 'The review is good, so this run gets time for the slow checks.' })
}

# The present state of all files, also new ones, as a tree in Git. Nothing in the folder changes.
function Get-WorkTreeId {
    param([Parameter(Mandatory)] [string] $WorktreePath)
    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('add', '--all'))
    $tree = (Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('write-tree')).StdOut.Trim()
    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('reset', '--quiet'))
    [void](Invoke-Git -WorkingDirectory $WorktreePath -Arguments @('add', '--intent-to-add', '--all'))
    return $tree
}

# Does one card from start to end. Every step writes its files to the folder of the run.
# Whatever goes wrong, the card gets a new status and a comment; it is never left hanging.
function Invoke-Run {
    param([Parameter(Mandatory)] $Issue)

    $number = [int]$Issue.number
    $runId = New-RunId
    $runDirectory = Join-Path $logRoot $runId
    New-Item -ItemType Directory -Force -Path $runDirectory | Out-Null
    $worktree = $null
    $manifestContext = $null
    # The other cards of this run, when it builds a bundle.
    $bundle = @()
    $finalReview = $null
    $finalValidation = $null
    $script:ResolvedModel = $null
    $script:CompletedIterations = 0
    $maxIterations = [int](Get-OptionalProperty -Object $workflowConfig -Name 'maxIterations' -Default 3)

    try {
        if ($maxIterations -lt 1) { throw 'workflow.maxIterations must be at least 1.' }
        $baseSha = Get-BaseSha
        $worktree = New-Worktree -RunId $runId -Title ([string]$Issue.title) -BaseSha $baseSha
        Write-JsonFile -Path (Join-Path $runDirectory 'worktree.json') -Value $worktree
        # Use the gates and context of the branch being built, not of the older
        # source checkout. This happens before the implementer can edit anything.
        $script:config = Read-JsonFile -Path (Join-Path $worktree.Path '.builder\config.json')
        $script:contextConfig = Get-OptionalProperty -Object $script:config -Name 'context'
        $manifestContext = New-TaskManifest -RunId $runId -RunDirectory $runDirectory -Number $number -WorktreePath $worktree.Path -BaseSha $baseSha

        # This run is already in the count, because its manifest is written.
        $attemptNumber = Get-AttemptCount -Number $number -Body ([string]$manifestContext.Data.issue.body)
        $script:UseEscalatedModel = $attemptNumber -gt 1 -and $attemptNumber -ge (Get-WorkflowNumber -Name 'maxAttempts' -Default 2)
        $script:CardModel = Get-CardModel -Body ([string]$manifestContext.Data.issue.body)

        # Prove the unmodified base is healthy before spending model time on it.
        $baselineDirectory = Join-Path $runDirectory 'baseline'
        New-Item -ItemType Directory -Force -Path $baselineDirectory | Out-Null
        # The last run usually tested exactly this version just before it was merged.
        $known = (Test-VersionTested -BaseSha $baseSha) -and (Initialize-TestedCopy -WorktreePath $worktree.Path)
        $baseline = if ($known) {
            Write-Host 'This version has passed all checks before. They are not repeated.'
            $summary = [ordered]@{ allPassed = $true; testedBefore = $true; gates = @() }
            Write-JsonFile -Path (Join-Path $baselineDirectory 'validation.json') -Value $summary
            $summary
        } else { Invoke-Gates -WorktreePath $worktree.Path -IterationDirectory $baselineDirectory }
        Reset-LineEndingNoise -WorktreePath $worktree.Path -BaseSha $baseSha
        if (-not $baseline.allPassed) {
            # One chance failure must not stop the whole queue. Keep its logs and try once more.
            $firstTry = Join-Path $runDirectory 'baseline-first-try'
            Move-Item -LiteralPath $baselineDirectory -Destination $firstTry
            New-Item -ItemType Directory -Force -Path $baselineDirectory | Out-Null
            Write-Warning "The $(Get-BaseBranch) branch failed its own checks. Running them once more. First logs: $firstTry"
            $baseline = Invoke-Gates -WorktreePath $worktree.Path -IterationDirectory $baselineDirectory
            Reset-LineEndingNoise -WorktreePath $worktree.Path -BaseSha $baseSha
        }
        if (-not $baseline.allPassed) {
            # Not this card's fault: put it back and pause the queue on this base.
            Write-TextFile -Path (Get-BrokenBasePath -BaseSha $baseSha) -Content $baselineDirectory
            throw "The $(Get-BaseBranch) branch fails its own checks before any change. The queue is paused until the branch changes or 20 minutes pass. See $baselineDirectory."
        }
        if (-not $known) { Add-TestedVersion -WorktreePath $worktree.Path -Commit $baseSha }
        $isVisual = [string]$Issue.body -match '(?im)^##[ \t]+visual check'
        if ($isVisual) { Write-Host 'Taking pictures before the change.' }
        $beforeImages = @(if ($isVisual) { Invoke-CaptureStep -WorktreePath $worktree.Path -Destination $baselineDirectory })

        $quickCompile = New-QuickCompile -WorktreePath $worktree.Path

        $maxRepairs = Get-WorkflowNumber -Name 'maxRepairs' -Default 3
        $patchPath = Join-Path $runDirectory 'earlier-work.patch'
        $earlierWork = Get-EarlierWork -Number $number -Body ([string]$manifestContext.Data.issue.body) -RunId $runId -PatchPath $patchPath
        $carried = $null -ne $earlierWork -and $earlierWork.RunId -and (Restore-EarlierWork -WorktreePath $worktree.Path -BaseSha $baseSha -PatchPath $patchPath -KeepConflicts:(Test-Draft -RunId $earlierWork.RunId))
        if ($carried) {
            Write-JsonFile -Path (Join-Path $runDirectory 'earlier-work.json') -Value $earlierWork
            Write-Host "Continuing from the work of run $($earlierWork.RunId)."
            if ($script:ConflictFiles.Count -gt 0) {
                $earlierWork.ReadyForReview = $false
                $earlierWork.Feedback = "The base branch changed in the meantime. These files have conflict marks of Git (<<<<<<<, =======, >>>>>>>): $($script:ConflictFiles -join ', '). Keep what both sides want and remove all marks. `n$($earlierWork.Feedback)"
            }
        }
        $nextFeedback = New-FirstFeedback -Work $earlierWork -Applied ([bool]$carried)
        # Work that passed the checks but was never reviewed needs no new pass first.
        $skipImplementer = [bool]($carried -and $earlierWork.ReadyForReview)
        $script:ConflictFiles = @()
        $skipReason = if ($skipImplementer) { "Checks and review of the work of run $($earlierWork.RunId), without a new pass." }
        # The fast lane: code that is finished in the card goes straight to the checks.
        $codeFromCard = $false
        $cardPatch = Get-CardPatch -Body ([string]$manifestContext.Data.issue.body)
        if ($cardPatch -and -not $carried) {
            $cardPatchPath = Join-Path $runDirectory 'card.patch'
            Write-TextFile -Path $cardPatchPath -Content $cardPatch
            $codeFromCard = Restore-EarlierWork -WorktreePath $worktree.Path -BaseSha $baseSha -PatchPath $cardPatchPath
            if ($codeFromCard) {
                Write-Host 'The finished code of the card goes straight to the checks.'
                $skipImplementer = $true
                $skipReason = 'Checks and review of the finished code in the card, without an implementer.'
                if ($attemptNumber -le 1 -and -not (Test-MustRunAlone -Number $number -Body ([string]$manifestContext.Data.issue.body))) {
                    $bundle = @(Add-BundleCards -First $number -WorktreePath $worktree.Path -BaseSha $baseSha -RunDirectory $runDirectory -Pictures $isVisual)
                }
            } else {
                Write-Host 'The finished code of the card does not fit the project any more. The implementer puts it in.'
                $nextFeedback += "`n`nThe code under `"## Finished code`" could not be applied by itself, because the files have changed since. Put it in by hand and adapt it to the present files."
            }
        }
        # A round (iteration) ends with a review. Inside a round, errors of the checks go straight
        # back to the implementer, which costs no review. Checks with "afterReview" are slow. They run
        # once the review is good, so that no time goes to code that the reviewer still wants changed.
        $lateNames = @(Get-StageGates -Stage Late | ForEach-Object { [string]$_.name })
        # The version that the reviewer approved before a slow check failed.
        $approvedTree = ''
        for ($iteration = 1; $iteration -le $maxIterations; $iteration++) {
            $script:CompletedIterations = $iteration
            $iterationDirectory = Join-Path $runDirectory ("iteration-{0:D2}" -f $iteration)
            $validation = $null
            $diffSnapshot = $null
            $hasChanges = $false
            for ($repair = 0; $repair -le $maxRepairs; $repair++) {
                $passDirectory = if ($repair -eq 0) { $iterationDirectory } else { Join-Path $iterationDirectory ("repair-{0:D2}" -f $repair) }
                New-Item -ItemType Directory -Force -Path $passDirectory | Out-Null
                if ($skipImplementer) {
                    $skipImplementer = $false
                    $script:ResolvedModel = @(Get-ModelCandidates)[0]
                    Write-TextFile -Path (Join-Path $passDirectory 'continued.log') -Content $skipReason
                } else {
                $codeFromCard = $false
                $implementerPrompt = New-ImplementerPrompt -WorktreePath $worktree.Path -Manifest $manifestContext -Iteration $iteration -MaxIterations $maxIterations -Feedback $nextFeedback -QuickCompile $quickCompile
                $implementerPromptPath = Join-Path $passDirectory 'implementer-prompt.md'
                Write-TextFile -Path $implementerPromptPath -Content $implementerPrompt
                try {
                    $implementer = Invoke-Codex -Role 'implementer' -Prompt $implementerPrompt -WorktreePath $worktree.Path -RunDirectory $runDirectory -IterationDirectory $passDirectory -SchemaPath (Join-Path $orchestratorRoot 'schemas\implementer.schema.json') -Sandbox 'workspace-write' -TimeoutSeconds (Get-WorkflowNumber -Name 'implementerTimeoutSeconds' -Default 1200)
                    if ($null -eq $script:ResolvedModel) { $script:ResolvedModel = $implementer.Model }
                    Write-CodexRecord -Response $implementer -Path (Join-Path $passDirectory 'implementation.json') -PromptPath $implementerPromptPath
                } catch {
                    # A timed-out pass may still have left useful edits. Check them.
                    if ($_.Exception.Message -notmatch 'timed out') { throw }
                    Write-TextFile -Path (Join-Path $passDirectory 'implementer-timeout.log') -Content $_.Exception.Message
                    if ($null -eq $script:ResolvedModel) { $script:ResolvedModel = @(Get-ModelCandidates)[0] }
                }
                }

                $reverted = @(Reset-ProtectedPaths -WorktreePath $worktree.Path -BaseSha $baseSha)
                # Intent-to-add makes new files visible to the diff and whitespace checks.
                [void](Invoke-Git -WorkingDirectory $worktree.Path -Arguments @('add', '--intent-to-add', '--all'))
                Write-Host 'Running the project checks.'
                $validation = Invoke-Gates -WorktreePath $worktree.Path -IterationDirectory $passDirectory -Stage Early
                Reset-LineEndingNoise -WorktreePath $worktree.Path -BaseSha $baseSha
                [void](Invoke-Git -WorkingDirectory $worktree.Path -Arguments @('add', '--intent-to-add', '--all'))
                $diffSnapshot = Get-WorktreeSnapshot -WorktreePath $worktree.Path -BaseSha $baseSha
                Write-JsonFile -Path (Join-Path $passDirectory 'diff-snapshot.json') -Value $diffSnapshot
                $hasChanges = -not [string]::IsNullOrWhiteSpace([string]$diffSnapshot.status)
                if ($validation.allPassed -and $hasChanges) { break }
                if ($bundle.Count -gt 0) {
                    # This failure may belong to another card. Test the first card alone.
                    Split-Bundle -FirstIssue $manifestContext.Data.issue -Cards $bundle -WorktreePath $worktree.Path -BaseSha $baseSha -RunDirectory $runDirectory
                    $bundle = @(); $skipImplementer = $true; $maxRepairs++
                    continue
                }
                $nextFeedback = if (-not $hasChanges) {
                    'You finished without changing any file. That is a failure. Start with step 1 of the card, edit the files it names, and complete every step. If one step is unclear, choose the simplest reading and continue.'
                } else {
                    New-GateFeedback -Validation $validation -Reverted $reverted
                }
            }
            $finalValidation = $validation

            if (-not $validation.allPassed -or -not $hasChanges) {
                # Reviewing code that does not build wastes a model call.
                $review = [pscustomobject]@{
                    verdict = 'changes_requested'
                    summary = 'The project checks did not pass, or nothing was changed, after the allowed repair passes.'
                    requirements = @()
                    findings = @([pscustomobject]@{ id = 'GATES'; severity = 'blocker'; title = 'Checks failed or no change was made'; file = ''; line = 0; explanation = (Get-TailText -Text $nextFeedback -MaxChars 3000); suggestedFix = 'Fix the reported error.' })
                    humanReviewFocus = @()
                }
                Write-JsonFile -Path (Join-Path $iterationDirectory 'review.json') -Value $review
                $finalReview = $review
                continue
            }

            Add-TimeToFinish
            if ($isVisual) { Write-Host 'Taking pictures after the change.' }
            $afterImages = @(if ($isVisual) { Invoke-CaptureStep -WorktreePath $worktree.Path -Destination $iterationDirectory })
            $imageNote = if ($beforeImages.Count -gt 0 -and $afterImages.Count -gt 0) {
                'Attached images, in order. BEFORE: ' + (($beforeImages | ForEach-Object { Split-Path -Leaf $_ }) -join ', ') + '. AFTER: ' + (($afterImages | ForEach-Object { Split-Path -Leaf $_ }) -join ', ') + '.'
            } elseif ($isVisual) {
                'No screenshots could be rendered for this run. Judge the code only and list the visual check under humanReviewFocus.'
            } else { 'This card has no visual check.' }
            $statsPath = Join-Path $iterationDirectory 'views.json'
            $beforeStatsPath = Join-Path $baselineDirectory 'views.json'
            if ($isVisual -and (Test-Path -LiteralPath $beforeStatsPath -PathType Leaf)) {
                $imageNote += "`nRender cost per view before the change (the baseline): " + (Get-Content -Raw -LiteralPath $beforeStatsPath)
            }
            if ($isVisual -and (Test-Path -LiteralPath $statsPath -PathType Leaf)) {
                $imageNote += "`nRender cost per view after the change: " + (Get-Content -Raw -LiteralPath $statsPath)
                $imageNote += "`n" + (Invoke-SpeedCheck -WorktreePath $worktree.Path -BaseSha $baseSha -BaselineDirectory $baselineDirectory -IterationDirectory $iterationDirectory -CardText ([string]$manifestContext.Data.issue.body))
            }
            $gateNote = $validation | ConvertTo-Json -Depth 40
            if ($lateNames.Count -gt 0) {
                $gateNote += "`nThese checks are slow and run after your approval: $($lateNames -join ', '). Nothing is merged before they pass. Do not mark a criterion as unmet because their result is missing."
            }
            if ($approvedTree) {
                $sinceThen = (Invoke-Git -WorkingDirectory $worktree.Path -Arguments @('diff', '--no-ext-diff', $approvedTree, (Get-WorkTreeId -WorktreePath $worktree.Path))).StdOut
                $gateNote += "`n`nAn earlier version of this work was approved. Then a slow check failed, and it was repaired. Judge only this repair, and whether it weakens a check or breaks a criterion:`n" + (Get-ShortText -Text $sinceThen -MaxChars 40000)
            }
            $taskBody = [string]$manifestContext.Data.issue.body
            if ($bundle.Count -gt 0) {
                $taskBody = "This change contains $($bundle.Count + 1) cards that were built together. Check the acceptance criteria of every card.`n`n# Card #${number}: $($manifestContext.Data.issue.title)`n`n$taskBody"
                foreach ($card in $bundle) { $taskBody += "`n`n# Card #$($card.number): $($card.title)`n`n$($card.body)" }
            }
            $reviewPrompt = New-Prompt -TemplateName 'reviewer.md' -Values @{
                WORKTREE = $worktree.Path
                ITERATION = $iteration
                MAX_ITERATIONS = $maxIterations
                TASK_TITLE = (@([string]$manifestContext.Data.issue.title) + @($bundle | ForEach-Object { $_.title })) -join ' + '
                TASK_BODY = $taskBody
                SKILLS = $manifestContext.Context
                GATES = $gateNote
                IMAGES = $imageNote
                DIFF = (($diffSnapshot.status + "`n`n" + $diffSnapshot.diff + "`n" + $diffSnapshot.untracked))
            }
            $reviewPromptPath = Join-Path $iterationDirectory 'reviewer-prompt.md'
            Write-TextFile -Path $reviewPromptPath -Content $reviewPrompt
            $attached = @(if ($beforeImages.Count -gt 0 -and $afterImages.Count -gt 0) { $beforeImages; $afterImages })
            $reviewerModel = [string](Get-OptionalProperty -Object $modelConfig -Name 'reviewer' -Default '')
            # Finished code usually comes from the assistant, often a Claude model as well. Then the
            # normal model is the independent one.
            $reviewer = if ($reviewerModel -and -not $codeFromCard) {
                Invoke-ClaudeReviewer -Model $reviewerModel -Prompt $reviewPrompt -RunDirectory $runDirectory -IterationDirectory $iterationDirectory -SchemaPath (Join-Path $orchestratorRoot 'schemas\reviewer.schema.json') -Images $attached
            }
            if ($null -eq $reviewer) {
                $reviewer = Invoke-Codex -Role 'reviewer' -Prompt $reviewPrompt -WorktreePath $worktree.Path -RunDirectory $runDirectory -IterationDirectory $iterationDirectory -SchemaPath (Join-Path $orchestratorRoot 'schemas\reviewer.schema.json') -Sandbox 'read-only' -Images $attached
            }
            Write-CodexRecord -Response $reviewer -Path (Join-Path $iterationDirectory 'reviewer-run.json') -PromptPath $reviewPromptPath
            try {
                $review = Convert-StructuredResponse -Raw $reviewer.Raw -Role 'reviewer'
            } catch {
                $review = [pscustomobject]@{
                    verdict = 'changes_requested'
                    summary = $_.Exception.Message
                    requirements = @()
                    findings = @([pscustomobject]@{ id = 'REVIEW-JSON'; severity = 'blocker'; title = 'Reviewer output was not structured JSON'; file = ''; line = 0; explanation = $_.Exception.Message; suggestedFix = 'Return JSON matching the reviewer schema.' })
                    humanReviewFocus = @()
                }
            }
            $tooSlow = Get-SpeedCeilingFinding -IterationDirectory $iterationDirectory
            if ($null -ne $tooSlow) {
                $review.verdict = 'changes_requested'
                $review.findings = @($review.findings) + $tooSlow
                $review.summary = "$($tooSlow.title). $($tooSlow.explanation) $($review.summary)"
            }
            Write-JsonFile -Path (Join-Path $iterationDirectory 'review.json') -Value $review
            $decision = Test-ReviewDecision -Review $review -Validation $validation
            Write-JsonFile -Path (Join-Path $iterationDirectory 'decision.json') -Value $decision
            $finalReview = $review
            $lateFailed = $false
            if ($decision.Approved) {
                if ($lateNames.Count -eq 0) { break }
                Add-TimeToFinish -For 'slow checks'
                Write-Host 'The review is good. Running the slow checks.'
                $approvedTree = Get-WorkTreeId -WorktreePath $worktree.Path
                $late = Invoke-Gates -WorktreePath $worktree.Path -IterationDirectory $iterationDirectory -Stage Late -FileName 'validation-after-review.json'
                Reset-LineEndingNoise -WorktreePath $worktree.Path -BaseSha $baseSha
                [void](Invoke-Git -WorkingDirectory $worktree.Path -Arguments @('add', '--intent-to-add', '--all'))
                $finalValidation = [ordered]@{ allPassed = [bool]($validation.allPassed -and $late.allPassed); gates = @($validation.gates) + @($late.gates) }
                if ($finalValidation.allPassed) { break }
                $lateFailed = $true
            }
            if ($bundle.Count -gt 0) {
                # Keep this review apart: its findings may be about another card.
                Move-Item -LiteralPath (Join-Path $iterationDirectory 'review.json') -Destination (Join-Path $iterationDirectory 'bundle-review.json')
                Split-Bundle -FirstIssue $manifestContext.Data.issue -Cards $bundle -WorktreePath $worktree.Path -BaseSha $baseSha -RunDirectory $runDirectory
                $bundle = @(); $skipImplementer = $true; $codeFromCard = $true; $maxIterations++
                $approvedTree = ''
                continue
            }
            $nextFeedback = if ($lateFailed) { New-GateFeedback -Validation $late } else { New-ReviewFeedback -Review $review }
        }

        # The rounds are over: make a pull request, or give the card back.
        if ($null -ne $finalReview -and (Test-ReviewDecision -Review $finalReview -Validation $finalValidation).Approved) {
            $prUrl = New-PullRequest -Number $number -WorktreePath $worktree.Path -Branch $worktree.Branch -RunDirectory $runDirectory -Manifest $manifestContext.Data -Validation $finalValidation -Review $finalReview -Bundle $bundle
            $final = [ordered]@{
                status = 'passed'
                runId = $runId
                issue = $number
                bundle = @($bundle | ForEach-Object { $_.number })
                model = $script:ResolvedModel
                reasoningEffort = [string](Get-OptionalProperty -Object $modelConfig -Name 'reasoningEffort')
                iterations = $script:CompletedIterations
                branch = $worktree.Branch
                worktree = $worktree.Path
                pullRequest = $prUrl
                validation = $finalValidation
                review = $finalReview
                completedUtc = (Get-Date).ToUniversalTime().ToString('o')
            }
            Write-JsonFile -Path (Join-Path $runDirectory 'final.json') -Value $final
            # From here on the work is safe on GitHub. A problem below is reported, but the pull
            # request stays.
            $integration = 'Pull request ready for review.'
            if ($AutoMerge) {
                try {
                    Merge-VerifiedPullRequest -PullRequest $prUrl -WorktreePath $worktree.Path -BaseSha $manifestContext.BaseSha
                    $integration = 'GitHub confirmed the verified pull request was merged.'
                    $final.status = 'merged'
                    Write-JsonFile -Path (Join-Path $runDirectory 'final.json') -Value $final
                    Add-TestedVersion -WorktreePath $worktree.Path
                    foreach ($finished in @($number) + @($bundle | ForEach-Object { $_.number })) { Set-ProjectStatus -Number $finished -Status 'Done' }
                } catch {
                    $integration = "Automatic integration needs attention. See the run's integration-error.log."
                    Write-TextFile -Path (Join-Path $runDirectory 'integration-error.log') -Content $_.Exception.ToString()
                    if ($final.status -ne 'merged') {
                        $final.status = 'merge_blocked'
                        Write-JsonFile -Path (Join-Path $runDirectory 'final.json') -Value $final
                        try { foreach ($waiting in @($number) + @($bundle | ForEach-Object { $_.number })) { Set-ProjectStatus -Number $waiting -Status ([string]$githubConfig.blockedStatus) } } catch {
                            Write-TextFile -Path (Join-Path $runDirectory 'status-error.log') -Content $_.Exception.ToString()
                        }
                    }
                }
            }
            $comment = @(
                '## Builder run passed'
                ''
                "- Run: $runId"
                "- Branch: $($worktree.Branch)"
                "- Model: $($script:ResolvedModel) ($($modelConfig.reasoningEffort))"
                "- Iterations: $($script:CompletedIterations)"
                '- Deterministic gates: passed'
                '- Structured review: approved'
                "- Pull request: $prUrl"
                "- Integration: $integration"
            ) -join [Environment]::NewLine
            try { Add-IssueComment -Number $number -Body $comment -RunDirectory $runDirectory } catch { Write-TextFile -Path (Join-Path $runDirectory 'comment-error.log') -Content $_.Exception.ToString() }
            foreach ($card in $bundle) {
                try { Add-IssueComment -Number $card.number -Body "$comment`n- Built together with card #$number. The pictures are there." -RunDirectory $runDirectory } catch { Write-TextFile -Path (Join-Path $runDirectory 'comment-error.log') -Content $_.Exception.ToString() }
            }
            try { Add-PictureComment -Number $number -RunDirectory $runDirectory } catch { Write-TextFile -Path (Join-Path $runDirectory 'pictures-error.log') -Content $_.Exception.ToString() }
            if ($final.status -eq 'merged') {
                # The work is on the base branch now, so its private copy can go, and that of its draft.
                if ($carried -and (Test-Draft -RunId $earlierWork.RunId)) {
                    $draftCopy = [string](Read-JsonFile -Path (Join-Path $logRoot "$($earlierWork.RunId)\worktree.json")).Path
                    [void](Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('worktree', 'remove', '--force', $draftCopy) -AllowFailure)
                }
                [void](Invoke-Git -WorkingDirectory $repositoryRoot -Arguments @('worktree', 'remove', '--force', $worktree.Path) -AllowFailure)
            }
            Write-Host "Issue #$number passed: $prUrl. $integration"
            Write-Host "Logs: $runDirectory"
            return
        }

        # No round was good enough.
        $outcome = Set-RetryOrBlocked -Number $number -Body ([string]$manifestContext.Data.issue.body)
        $final = [ordered]@{
            status = 'blocked'
            runId = $runId
            issue = $number
            model = $script:ResolvedModel
            reasoningEffort = [string](Get-OptionalProperty -Object $modelConfig -Name 'reasoningEffort')
            iterations = $script:CompletedIterations
            branch = if ($null -ne $worktree) { $worktree.Branch } else { $null }
            worktree = if ($null -ne $worktree) { $worktree.Path } else { $null }
            validation = $finalValidation
            review = $finalReview
            completedUtc = (Get-Date).ToUniversalTime().ToString('o')
        }
        Write-JsonFile -Path (Join-Path $runDirectory 'final.json') -Value $final
        $blockedComment = @(
            '## Builder run blocked'
            ''
            "The run used its maximum of $maxIterations implementer/reviewer iterations without passing all deterministic gates and review."
            $outcome
            ''
            "Last result: $([string]$finalReview.summary)"
            "Run ID: $runId"
            "Logs: $(Split-Path -Leaf $logRoot)\$runId in the Builder folder"
        ) -join [Environment]::NewLine
        try { Add-IssueComment -Number $number -Body $blockedComment -RunDirectory $runDirectory } catch { Write-TextFile -Path (Join-Path $runDirectory 'comment-error.log') -Content $_.Exception.ToString() }
        if ($outcome -match 'is Blocked') {
            try { Add-PictureComment -Number $number -RunDirectory $runDirectory } catch { Write-TextFile -Path (Join-Path $runDirectory 'pictures-error.log') -Content $_.Exception.ToString() }
        }
        Write-Host "Issue #$number did not pass. $outcome Logs: $runDirectory"
    } catch {
        # Something broke, or the time or the plan of Codex ran out. What happens to the card
        # depends on whether the card is to blame.
        $errorText = $_.Exception.ToString()
        $errorSummary = Get-ShortText -Text $_.Exception.Message -MaxChars 1500
        Write-TextFile -Path (Join-Path $runDirectory 'error.log') -Content $errorText
        Write-JsonFile -Path (Join-Path $runDirectory 'final.json') -Value ([ordered]@{ status = 'error'; runId = $runId; issue = $number; error = $errorText; worktree = $worktree; completedUtc = (Get-Date).ToUniversalTime().ToString('o') })
        $outcome = 'The card is Blocked.'
        # The cards that joined this run are not to blame. They go back to their place.
        try { Restore-BundleCards -Cards $bundle } catch { Write-TextFile -Path (Join-Path $runDirectory 'bundle-error.log') -Content $_.Exception.ToString() }
        try {
            if (Test-Path -LiteralPath (Join-Path $runDirectory 'usage-limit.log') -PathType Leaf) {
                $outcome = 'The card went back to the queue. This attempt does not count.'
                Set-ProjectStatus -Number $number -Status ([string]$githubConfig.readyStatus)
            } elseif ($null -ne $manifestContext -and $errorText -match 'worker batch deadline was reached') {
                $body = [string]$manifestContext.Data.issue.body
                # The file time-limit.log can make this attempt free. Compare the count before and after.
                $countBefore = Get-AttemptCount -Number $number -Body $body
                Write-TextFile -Path (Join-Path $runDirectory 'time-limit.log') -Content $errorSummary
                if ((Get-AttemptCount -Number $number -Body $body) -lt $countBefore) {
                    $outcome = 'The time for this start was over. The card went back to the queue, and the next start continues from this work. This attempt does not count.'
                    Set-ProjectStatus -Number $number -Status ([string]$githubConfig.readyStatus)
                } else {
                    $outcome = Set-RetryOrBlocked -Number $number -Body $body
                }
            } elseif ($null -ne $manifestContext -and $errorText -notmatch 'fails its own checks') {
                $outcome = Set-RetryOrBlocked -Number $number -Body ([string]$manifestContext.Data.issue.body)
            } elseif ($errorText -match 'fails its own checks') {
                $outcome = 'The card went back to the queue unchanged.'
                Set-ProjectStatus -Number $number -Status ([string]$githubConfig.readyStatus)
            } else {
                Set-ProjectStatus -Number $number -Status ([string]$githubConfig.blockedStatus)
            }
        } catch { Write-TextFile -Path (Join-Path $runDirectory 'status-error.log') -Content $_.Exception.ToString() }
        $errorComment = @('## Builder run needs attention', '', "The worker could not complete this issue: $errorSummary", $outcome, "Run ID: $runId", "Logs: $(Split-Path -Leaf $logRoot)\$runId in the Builder folder") -join [Environment]::NewLine
        try { Add-IssueComment -Number $number -Body $errorComment -RunDirectory $runDirectory } catch { Write-TextFile -Path (Join-Path $runDirectory 'comment-error.log') -Content $_.Exception.ToString() }
        if ($outcome -match 'is Blocked') {
            try { Add-PictureComment -Number $number -RunDirectory $runDirectory } catch { Write-TextFile -Path (Join-Path $runDirectory 'pictures-error.log') -Content $_.Exception.ToString() }
        }
        Write-Error "Issue #$number failed. $outcome Logs: $runDirectory" -ErrorAction Continue
    }
}

# ------------------------------------------------------------------------------
# The queue
# ------------------------------------------------------------------------------

# Puts cards back into the queue that a stopped Builder left "In progress".
function Restore-OrphanedIssues {
    # This worker holds the only lock, so a planned card still marked as running
    # was left behind by a run that was killed (sleep, sign-out or time limit).
    $repository = '{0}/{1}' -f $repositoryConfig.owner, $repositoryConfig.name
    foreach ($item in Get-ProjectItems) {
        if ((Get-ProjectQueueValue -Item $item) -ne [string]$githubConfig.workingStatus) { continue }
        $content = Get-OptionalProperty -Object $item -Name 'content'
        if ($null -eq $content -or [string]$content.type -ne 'Issue' -or [string]$content.repository -ne $repository) { continue }
        $issue = Get-TaskIssue -Number ([int]$content.number)
        if ([string]$issue.state -ne 'OPEN') { continue }
        if (@($issue.labels | Where-Object { $_.name -eq 'agent-planned' }).Count -eq 0) { continue }
        # A card that had joined the run of another card goes back to its place.
        $joined = Get-ChildItem -Path (Join-Path $logRoot '*\bundle.json') -File -ErrorAction SilentlyContinue | Sort-Object FullName -Descending |
            Where-Object { -not (Test-Path -LiteralPath (Join-Path $_.DirectoryName 'final.json') -PathType Leaf) } |
            ForEach-Object { (Read-JsonFile -Path $_.FullName).cards } | Where-Object { [int]$_.number -eq [int]$issue.number } | Select-Object -First 1
        if ($null -ne $joined) {
            Restore-BundleCards -Cards @($joined)
            Write-Host "Issue #$($issue.number) went back to '$($joined.status)': the run that it had joined was interrupted."
            continue
        }
        $outcome = Set-RetryOrBlocked -Number ([int]$issue.number) -Body ([string]$issue.body)
        Write-Host "Issue #$($issue.number) was left running by an interrupted worker. $outcome"
    }
}

# The main loop: takes cards from the board, one at a time, until the time is over or, with
# -Once, until the number of cards per start is reached.
function Invoke-QueueWorker {
    $pollSeconds = [int](Get-OptionalProperty -Object $workflowConfig -Name 'pollIntervalSeconds' -Default 30)
    if ($pollSeconds -lt 5) { throw 'workflow.pollIntervalSeconds must be at least 5 seconds.' }
    $repoKey = ('{0}-{1}' -f $repositoryConfig.owner, $repositoryConfig.name) -replace '[^A-Za-z0-9_.-]', '-'
    # Only one Builder per project on this computer. Two would take the same card.
    $mutex = [System.Threading.Mutex]::new($false, "Local\CodexBuilder-$repoKey")
    $ownsMutex = $false
    try {
        try { $ownsMutex = $mutex.WaitOne(0) }
        # The last Builder was stopped by force. The lock is ours now.
        catch [System.Threading.AbandonedMutexException] { $ownsMutex = $true }
        if (-not $ownsMutex) { throw "A Builder worker is already running for $($repositoryConfig.owner)/$($repositoryConfig.name) on this machine." }
        Write-Host "Watching GitHub Project $($githubConfig.owner)/$($githubConfig.number) for Approved issues in $($repositoryConfig.owner)/$($repositoryConfig.name)."
        Write-Host 'Use the Project board to approve work. Press Ctrl+C to stop this worker.'
        if ($AutoMerge) { Restore-OrphanedIssues }
        Update-LocalBranches
        $cardsPerLaunch = Get-WorkflowNumber -Name 'cardsPerLaunch' -Default 1
        $processed = 0
        do {
            if (-not [string]::IsNullOrWhiteSpace((Get-GitStatus))) {
                Write-Warning 'The solution checkout has local changes. The worker will not claim an issue until it is clean.'
                if ($Once) { return }
                Start-Sleep -Seconds $pollSeconds
                continue
            }
            $limitEnd = Get-ActiveUsageLimit
            if ($null -ne $limitEnd) {
                Write-Host "The Codex usage limit was reached. No card will be claimed before $($limitEnd.ToString('yyyy-MM-dd HH:mm'))."
                if ($Once) { return }
                Start-Sleep -Seconds $pollSeconds
                continue
            }
            try {
                # No card can pass while the base branch itself is broken.
                $baseSha = Get-BaseSha
                if (Test-BaseBroken -BaseSha $baseSha) {
                    Write-Warning "The $(Get-BaseBranch) branch recently failed its own checks twice. No card will be claimed until it changes or 20 minutes have passed."
                    if ($Once) { return }
                    Start-Sleep -Seconds $pollSeconds
                    continue
                }
                $issue = Get-NextReadyIssue
                if ($null -eq $issue -and $ReleasePlanned) {
                    $issue = Release-NextPlannedIssue
                }
                if ($null -eq $issue) {
                    if ($Once) { Write-Host 'No approved actionable issue is waiting.'; return }
                    Start-Sleep -Seconds $pollSeconds
                    continue
                }
                # Look once more before claiming: the card may have been moved.
                $currentItem = Find-ProjectItemForIssue -Number ([int]$issue.number)
                if ($null -eq $currentItem -or (Get-ProjectQueueValue -Item $currentItem) -ne [string]$githubConfig.readyStatus) {
                    Write-Host "Issue #$($issue.number) changed in the Project before it could be claimed; checking again."
                    continue
                }
                Set-ProjectStatus -Number ([int]$issue.number) -Status ([string]$githubConfig.workingStatus)
                Write-Host "Claimed issue #$($issue.number): $($issue.title)"
                $drafts = @(Start-Drafts -Beside $issue -BaseSha $baseSha)
                try { Invoke-Run -Issue $issue } finally { foreach ($draft in $drafts) { Wait-Draft -Process $draft } }
                $processed++
            } catch {
                Write-Warning "Queue check failed: $($_.Exception.Message)"
                if ($Once) { throw }
                Start-Sleep -Seconds $pollSeconds
            }
        # With -Once, another card starts only when enough time is left for it.
        } while ((-not $Once -and [datetime]::UtcNow -lt $batchDeadline) -or
            ($Once -and $processed -lt $cardsPerLaunch -and [datetime]::UtcNow.AddMinutes((Get-WorkflowNumber -Name 'minutesNeededPerCard' -Default 25)) -lt $batchDeadline))
    } finally {
        if ($ownsMutex) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

# ------------------------------------------------------------------------------
# Start
# ------------------------------------------------------------------------------

if ($DraftCard -gt 0) { Invoke-Draft -Number $DraftCard -BaseSha $DraftBase; return }
Invoke-Validation
if ($CheckOnly) { Write-Host 'Builder setup check passed.'; return }
Invoke-QueueWorker
