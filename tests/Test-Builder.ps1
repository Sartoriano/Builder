# Tests Builder from start to end with stand-ins for GitHub and Codex.
# It needs only Git and PowerShell 7: no account, no network and no model.
#   pwsh -File tests/Test-Builder.ps1                 all tests
#   pwsh -File tests/Test-Builder.ps1 -Only hint      tests with "hint" in their name
# The tests run in four processes at once. -Parts 1 runs them one after another.
param([string] $Only = '', [switch] $Keep, [int] $Parts = 4, [int] $Part = 0)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

if ($Part -eq 0 -and $Parts -gt 1 -and -not $Only) {
    $jobs = foreach ($number in 1..$Parts) {
        $arguments = @('-NoProfile', '-File', "`"$PSCommandPath`"", '-Parts', $Parts, '-Part', $number) + $(if ($Keep) { '-Keep' })
        $log = [System.IO.Path]::GetTempFileName()
        $process = Start-Process pwsh -ArgumentList $arguments -NoNewWindow -PassThru -RedirectStandardOutput $log
        [void]$process.Handle
        [pscustomobject]@{ Process = $process; Log = $log }
    }
    $passed = 0; $broken = 0
    foreach ($job in $jobs) {
        $job.Process.WaitForExit()
        $text = @(Get-Content -LiteralPath $job.Log)
        Remove-Item -LiteralPath $job.Log
        $text | Where-Object { $_ -notmatch '^\d+ of \d+ tests passed\.$' } | Write-Host
        $passed += @($text | Where-Object { $_ -match '^PASS ' }).Count
        # A process that stops early fails as well, even when it printed no failure.
        if ($job.Process.ExitCode -ne 0 -or -not ($text -match '^\d+ of \d+ tests passed\.$')) { $broken++ }
    }
    Write-Host "$passed tests passed. $broken of $Parts parts failed."
    exit ([int]($broken -gt 0 -or $passed -eq 0))
}
# Everything the tests make is in this folder. It is removed at the end when all tests pass.
$work = Join-Path ([System.IO.Path]::GetTempPath()) "builder-tests-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$standIns = Join-Path $PSScriptRoot 'stand-ins'
$failed = [System.Collections.Generic.List[string]]::new()
$count = 0
$seen = 0
# The tests change these variables. They are put back at the end.
$savedPath = $env:PATH
$changed = 'BUILDER_TEST_STATE', 'GIT_SSH_COMMAND', 'GIT_SSH_VARIANT', 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM'
$saved = @{}; foreach ($name in $changed) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }

# Only these folders are searched, so the real gh, codex and claude can never run.
$tools = @($standIns) + @(foreach ($tool in 'git', 'pwsh', 'powershell') { Split-Path -Parent (Get-Command $tool -CommandType Application | Select-Object -First 1).Source }) + "$env:SystemRoot\System32"
# Git for Windows brings its own sh.
$shell = (git --exec-path) -replace '/(ucrt64|mingw64|mingw32|clangarm64)/.*$', '/usr/bin/sh.exe'
if (-not (Test-Path -LiteralPath $shell)) { throw "The shell of Git for Windows was not found: $shell" }
$dotnet = Get-Command dotnet -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1

# Fails the test with this message when the condition is not true.
function Assert($Condition, [string] $Message) { if (-not $Condition) { throw $Message } }

# A card for the stand-in board. By default it is approved and has one acceptance criterion.
function New-Card {
    param([int] $Number, [string] $Status = 'Approved', $Priority = $null, [string] $Body = '', [string[]] $Labels = @('agent-planned'), [string] $State = 'OPEN')
    if (-not $Body) { $Body = "## Goal`n`nChange the value.`n`n## Acceptance criteria`n`n- [ ] The value is new." }
    return [ordered]@{ number = $Number; title = "Card $Number"; body = $Body; state = $State; status = $Status; priority = $Priority; labels = $Labels }
}

# A small project with one check: value.txt must not contain "bad". Implementer and Reviewer
# are lists of what the stand-in for Codex does, one entry per call. A reviewer without an
# entry approves.
function New-Scene {
    param([object[]] $Cards, [object[]] $Implementer = @(), [object[]] $Reviewer = @(), [hashtable] $Config = @{}, [hashtable] $Files = @{}, [hashtable] $Workflow = @{}, [hashtable] $Model = @{})

    $scene = Join-Path $work ([guid]::NewGuid().ToString('N').Substring(0, 8))
    # Builder allows one worker per project, so every test has a project of its own.
    $shop = "shop-$(Split-Path -Leaf $scene)"
    $builder = Join-Path $scene 'builder'; $project = Join-Path $scene 'project'
    New-Item -ItemType Directory -Force -Path $builder, $project, "$scene\remotes\example" | Out-Null
    foreach ($part in 'run.ps1', 'config', 'prompts', 'schemas') { Copy-Item -Recurse -LiteralPath (Join-Path $root $part) -Destination $builder }
    Remove-Item -LiteralPath "$builder\config\settings.local.json" -ErrorAction SilentlyContinue
    if ($Workflow.Count -or $Model.Count) { @{ workflow = $Workflow; model = $Model } | ConvertTo-Json | Set-Content "$builder\config\settings.local.json" }

    $settings = [ordered]@{
        version = 1
        repository = @{ owner = 'example'; name = $shop; baseBranch = 'main'; branchPrefix = 'feature' }
        githubProject = @{ owner = 'example'; number = 1; statusField = 'Status'; readyStatus = 'Approved'; workingStatus = 'In progress'; blockedStatus = 'Blocked' }
        context = @{ files = @('AGENTS.md') }
        protectedPaths = @('check.ps1')
        gates = @(@{ name = 'check'; command = 'pwsh'; arguments = @('-NoProfile', '-File', 'check.ps1') })
    }
    foreach ($key in $Config.Keys) { $settings[$key] = $Config[$key] }
    $all = @{
        '.builder/config.json' = ($settings | ConvertTo-Json -Depth 10)
        '.gitignore' = "obj/`nbin/`n.fast/`n"
        'AGENTS.md' = "Rules of the shop.`n"
        'value.txt' = "old`n"
        'check.ps1' = "if ((Get-Content -Raw value.txt) -match 'bad') { 'VALUE_IS_BAD'; exit 1 }`n'fine'`n"
    }
    foreach ($key in $Files.Keys) { $all[$key] = $Files[$key] }
    foreach ($key in $all.Keys) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent (Join-Path $project $key)) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $project $key), $all[$key])
    }
    $env:BUILDER_TEST_STATE = $scene
    git init -q --bare -b main "$scene\remotes\example\$shop.git"
    git init -q -b main $project
    git -C $project add --all; git -C $project commit -qm 'Start'
    git -C $project remote add origin "git@test.invalid:example/$shop.git"
    $said = git -C $project push -q -u origin main 2>&1 | Out-String
    Assert ($LASTEXITCODE -eq 0) "The test project could not be made. $said"
    [ordered]@{ cards = $Cards; comments = @(); pulls = @(); history = @(); priorityError = ''; refusals = 0 } | ConvertTo-Json -Depth 10 | Set-Content "$scene\github.json"
    [ordered]@{ implementer = $Implementer; reviewer = $Reviewer; calls = @() } | ConvertTo-Json -Depth 10 | Set-Content "$scene\codex.json"
    return [pscustomobject]@{ Path = $scene; Builder = $builder; Project = $project; Remote = "$scene\remotes\example\$shop.git" }
}

# Runs the real run.ps1 on a test project and returns everything it printed.
function Start-Builder {
    param($Scene, [string[]] $Options = @('-Once', '-AutoMerge'))
    $env:BUILDER_TEST_STATE = $Scene.Path
    return (& pwsh -NoProfile -File (Join-Path $Scene.Builder 'run.ps1') -ProjectRoot $Scene.Project @Options 2>&1 | Out-String)
}
# The cards, comments and pull requests in the stand-in for GitHub.
function Get-GitHub($Scene) { Get-Content -Raw "$($Scene.Path)\github.json" | ConvertFrom-Json }
# Every call to the stand-in for Codex: its role, its model and the prompt it got.
function Get-Calls($Scene) { @((Get-Content -Raw "$($Scene.Path)\codex.json" | ConvertFrom-Json).calls) }
# Writes down what the next implementers and reviewers will do.
function Set-Plan($Scene, [object[]] $Implementer = @(), [object[]] $Reviewer = @()) {
    $plan = Get-Content -Raw "$($Scene.Path)\codex.json" | ConvertFrom-Json
    $plan.implementer = $Implementer; $plan.reviewer = $Reviewer
    $plan | ConvertTo-Json -Depth 20 | Set-Content "$($Scene.Path)\codex.json"
}
# Changes the stand-in board in the middle of a test, as a person would.
function Edit-GitHub($Scene, [scriptblock] $Change) {
    $github = Get-GitHub $Scene; & $Change $github
    $github | ConvertTo-Json -Depth 20 | Set-Content "$($Scene.Path)\github.json"
}
# A file as it is on main in the stand-in repository.
function Get-Value($Scene, [string] $File = 'value.txt') { return (git -C $Scene.Remote show "main:$File" | Out-String).Trim() }
# Two things an implementer can do: write good work, or work that the check refuses.
$good = @{ files = @{ 'value.txt' = "new`n" } }
$bad = @{ files = @{ 'value.txt' = "bad`n" } }

# Runs one test. With -Part, only every fourth test runs in this process.
function Test([string] $Name, [scriptblock] $Body) {
    if ($Only -and $Name -notlike "*$Only*") { return }
    $script:seen++
    if ($Part -gt 0 -and ($script:seen % $Parts) -ne ($Part % $Parts)) { return }
    $script:count++
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    try { & $Body; Write-Host ('PASS  {0} ({1:N0} s)' -f $Name, $clock.Elapsed.TotalSeconds) }
    catch { $script:failed.Add($Name); Write-Host "FAIL  $Name`n      $($_.Exception.Message)" }
}

try {
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    # Git gets a stand-in for ssh and settings of its own, so your real ones have no influence.
    $env:PATH = (@($tools) + (Split-Path -Parent $shell).Replace('/', '\') | Select-Object -Unique) -join ';'
    $env:GIT_SSH_COMMAND = "'$shell' '$((Join-Path $standIns 'ssh.sh').Replace('\', '/'))'"
    $env:GIT_SSH_VARIANT = 'simple'
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $env:GIT_CONFIG_GLOBAL = Join-Path $work 'gitconfig'
    "[user]`n`tname = Test`n`temail = test@example.com`n[core]`n`tautocrlf = false`n" | Set-Content $env:GIT_CONFIG_GLOBAL

    Test 'a good card is merged and Done' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good)
        $log = Start-Builder $scene
        $github = Get-GitHub $scene
        Assert ($github.cards[0].status -eq 'Done') "The card is '$($github.cards[0].status)'.`n$log"
        Assert ((Get-Value $scene) -eq 'new') 'The change is not on main.'
        Assert (@(git -C $scene.Remote branch --list 'feature/*').Count -eq 0) 'The branch of the run is still on GitHub.'
        Assert ($github.comments[0].body -match 'Builder run passed') 'The card has no comment.'
        Assert (@(Get-Calls $scene)[0].prompt -match 'Rules of the shop') 'The implementer did not get the rules of the project.'
        Assert ($log -notmatch 'VALUE_IS_BAD') 'The log is wrong.'
    }
    # A project with a slow check. It writes down which value it saw, and refuses "slow".
    $slowGates = @{ gates = @(
            @{ name = 'check'; command = 'pwsh'; arguments = @('-NoProfile', '-File', 'check.ps1') }
            @{ name = 'long'; command = 'pwsh'; arguments = @('-NoProfile', '-File', 'long.ps1'); afterReview = $true }) }
    $slowFiles = @{ 'long.ps1' = "`$v = (Get-Content -Raw value.txt).Trim()`nAdd-Content `"`$env:BUILDER_TEST_STATE/long.txt`" `$v`nif (`$v -match 'slow') { 'TOO_SLOW'; exit 1 }`n" }
    Test 'the slow check waits for the review' {
        $scene = New-Scene -Cards @(New-Card 1) -Config $slowGates -Files $slowFiles -Implementer @(@{ files = @{ 'value.txt' = "first`n" } }, $good) -Reviewer @(@{ severity = 'high'; title = 'Wrong value' })
        $log = Start-Builder $scene
        $github = Get-GitHub $scene
        Assert ($github.cards[0].status -eq 'Done' -and (Get-Value $scene) -eq 'new') "The card is '$($github.cards[0].status)'.`n$log"
        $tested = (Get-Content "$($scene.Path)\long.txt") -join ','
        Assert ($tested -eq 'old,new') "The slow check ran on: $tested"
        $reviews = @(Get-Calls $scene | Where-Object role -eq 'reviewer')
        Assert ($reviews.Count -eq 2 -and $reviews[0].prompt -match 'run after your approval: long') 'The reviewer does not know about the slow check.'
    }
    Test 'a repair after the slow check is reviewed again' {
        $scene = New-Scene -Cards @(New-Card 1) -Config $slowGates -Files $slowFiles -Implementer @(@{ files = @{ 'value.txt' = "slow`n" } }, $good)
        $log = Start-Builder $scene
        $github = Get-GitHub $scene
        Assert ($github.cards[0].status -eq 'Done' -and (Get-Value $scene) -eq 'new') "The card is '$($github.cards[0].status)'.`n$log"
        $calls = @(Get-Calls $scene)
        Assert (($calls.role -join ',') -eq 'implementer,reviewer,implementer,reviewer') "The calls were: $($calls.role -join ',')"
        Assert ($calls[2].prompt -match 'TOO_SLOW') 'The implementer did not get the output of the slow check.'
        Assert ($calls[3].prompt -match '(?s)Judge only this repair.*-slow\s+\+new') 'The reviewer did not get the repair.'
    }
    Test 'nothing is merged when the slow check keeps failing' {
        $scene = New-Scene -Cards @(New-Card 1) -Config $slowGates -Files $slowFiles -Workflow @{ maxIterations = 2; maxAttempts = 1 } -Implementer @(@{ files = @{ 'value.txt' = "slow`n" } }, @{ files = @{ 'value.txt' = "slower`n" } })
        $log = Start-Builder $scene
        $github = Get-GitHub $scene
        Assert ($github.cards[0].status -eq 'Blocked' -and (Get-Value $scene) -eq 'old' -and @($github.pulls).Count -eq 0) "The card is '$($github.cards[0].status)'.`n$log"
    }
    Test 'without AutoMerge the pull request waits for a person' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good)
        [void](Start-Builder $scene -Options '-Once')
        $github = Get-GitHub $scene
        Assert ($github.pulls[0].state -eq 'OPEN') 'The pull request is not open.'
        Assert ((Get-Value $scene) -eq 'old') 'Master was changed.'
    }
    # Card 1 has finished code, so the only one who writes is the draft of card 2.
    $quickCard = { param([string] $Files = 'value.txt')
        "## Files`n`n- $Files`n`n## Acceptance criteria`n`n- [ ] It works.`n`n## Finished code`n`n``````diff`ndiff --git a/value.txt b/value.txt`n--- a/value.txt`n+++ b/value.txt`n@@ -1 +1 @@`n-old`n+new`n```````n" }
    $other = "## Files`n`n- other.txt`n`n## Acceptance criteria`n`n- [ ] It works."
    Test 'the next card is written while this one is tested' {
        $scene = New-Scene -Cards @((New-Card 1 -Body (& $quickCard)), (New-Card 2 -Body $other)) -Workflow @{ writeAhead = $true; cardsPerLaunch = 1; maxAttempts = 2 } -Implementer @(@{ files = @{ 'other.txt' = "two`n" } })
        $log = Start-Builder $scene
        $github = Get-GitHub $scene
        Assert ($log -match 'Card #2 is written in the meantime') "No draft was started.`n$log"
        Assert ($github.cards[0].status -eq 'Done') "Card 1 is '$($github.cards[0].status)'.`n$log"
        Assert ($github.cards[1].status -eq 'Approved' -and @($github.pulls).Count -eq 1) 'The draft changed something on GitHub.'
        $log = Start-Builder $scene
        $github = Get-GitHub $scene
        Assert ($github.cards[1].status -eq 'Done') "Card 2 is '$($github.cards[1].status)'.`n$log"
        Assert ((Get-Value $scene) -eq 'new' -and (Get-Value $scene 'other.txt') -eq 'two') 'One of the two changes is not on main.'
        Assert (@(Get-Calls $scene | Where-Object role -eq 'implementer').Count -eq 1) 'The card was written twice.'
        Assert (@(Get-ChildItem "$($scene.Builder)\worktrees\*\*" -Directory).Count -eq 0) 'A private copy was left behind.'
    }
    Test 'several cards are written at the same time, but none that share a file' {
        $cards = @((New-Card 1 -Body (& $quickCard)), (New-Card 2 -Body $other), (New-Card 3 -Body $other), (New-Card 4 -Body $other.Replace('other.txt', 'third.txt')))
        $scene = New-Scene -Cards $cards -Workflow @{ writeAhead = $true; draftsAtOnce = 3; cardsPerLaunch = 1 } -Implementer @(@{ files = @{ 'other.txt' = "two`n" } }, @{ files = @{ 'third.txt' = "three`n" } })
        $log = Start-Builder $scene
        Assert ($log -match 'Card #2 is written in the meantime' -and $log -match 'Card #4 is written in the meantime') "Two drafts were expected.`n$log"
        Assert ($log -notmatch 'Card #3 is written in the meantime') "Card 3 shares a file with card 2.`n$log"
        Assert (@(Get-ChildItem "$($scene.Builder)\runs\*\draft.json").Count -eq 2) 'There are not two drafts.'
        Assert ((Get-GitHub $scene).cards[0].status -eq 'Done') "Card 1 did not pass.`n$log"
    }
    Test 'cards that share a code file are not written at the same time' {
        $scene = New-Scene -Cards @((New-Card 1 -Body (& $quickCard)), (New-Card 2 -Body $other.Replace('other.txt', 'value.txt'))) -Workflow @{ writeAhead = $true; cardsPerLaunch = 1 }
        $log = Start-Builder $scene
        Assert ($log -notmatch 'is written in the meantime') "A draft was started.`n$log"
        Assert ((Get-GitHub $scene).cards[0].status -eq 'Done') "Card 1 did not pass.`n$log"
    }
    Test 'a change of one line in a shared file does not stop writing ahead' {
        $scene = New-Scene -Cards @((New-Card 1 -Body (& $quickCard)), (New-Card 2 -Body $other.Replace('other.txt', 'other.txt, value.txt (one line)'))) -Workflow @{ writeAhead = $true; cardsPerLaunch = 1 } -Implementer @(@{ files = @{ 'other.txt' = "two`n" } })
        $log = Start-Builder $scene
        Assert ($log -match 'Card #2 is written in the meantime') "No draft was started.`n$log"
    }
    Test 'a draft that meets a change goes back to the implementer with the marks' {
        $scene = New-Scene -Cards @((New-Card 1 -Body (& $quickCard)), (New-Card 2 -Body $other)) -Workflow @{ writeAhead = $true; cardsPerLaunch = 1 } -Implementer @(@{ files = @{ 'other.txt' = "two`n"; 'value.txt' = "mine`n" } }, @{ files = @{ 'value.txt' = "both`n" } })
        [void](Start-Builder $scene)
        $log = Start-Builder $scene
        Assert ((Get-Value $scene) -eq 'both' -and (Get-Value $scene 'other.txt') -eq 'two') "The work was not put together.`n$log"
        Assert (@(Get-Calls $scene | Where-Object role -eq 'implementer')[1].prompt -match 'conflict marks of Git.*value\.txt') 'The implementer did not hear about the conflict.'
    }
    Test 'a draft that fails its checks is repaired and is no attempt' {
        $scene = New-Scene -Cards @((New-Card 1 -Body (& $quickCard '..value.txt')), (New-Card 2 -Body $other)) -Workflow @{ writeAhead = $true; cardsPerLaunch = 1; maxAttempts = 2 } -Model @{ preferred = 'normal'; escalated = 'strong' } -Files @{ 'check.ps1' = "if ((Test-Path other.txt) -and (Get-Content -Raw other.txt) -match 'bad') { 'VALUE_IS_BAD'; exit 1 }`n'fine'`n" } -Implementer @(@{ files = @{ 'other.txt' = "bad`n" } }, @{ files = @{ 'other.txt' = "two`n" } })
        [void](Start-Builder $scene)
        $log = Start-Builder $scene
        $writers = @(Get-Calls $scene | Where-Object role -eq 'implementer')
        Assert ((Get-Value $scene 'other.txt') -eq 'two') "The draft was not repaired.`n$log"
        Assert ($writers.Count -eq 2 -and $writers[1].prompt -match 'VALUE_IS_BAD') 'The errors did not go back to the implementer.'
        Assert ($writers[1].model -eq 'normal') 'The draft counted as an attempt.'
    }
    Test 'errors of the checks go back to the implementer' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($bad, $good)
        [void](Start-Builder $scene)
        $calls = @(Get-Calls $scene)
        Assert ($calls[1].role -eq 'implementer' -and $calls[1].prompt -match 'VALUE_IS_BAD') 'The second pass did not get the error text.'
        Assert (@($calls | Where-Object role -EQ 'reviewer').Count -eq 1) 'A failing version was reviewed.'
        Assert ((Get-Value $scene) -eq 'new') 'The change is not on main.'
    }
    Test 'findings of the reviewer go back to the implementer' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good, @{ files = @{ 'value.txt' = "newer`n" } }) -Reviewer @(@{ severity = 'medium'; title = 'Not new enough' })
        [void](Start-Builder $scene)
        Assert (@(Get-Calls $scene)[2].prompt -match 'Not new enough') 'The second round did not get the finding.'
        Assert ((Get-Value $scene) -eq 'newer') 'The second version is not on main.'
    }
    Test 'a medium finding sends the card back, even when the reviewer approves' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good, @{ files = @{ 'value.txt' = "newer`n" } }) -Reviewer @(@{ severity = 'medium'; title = 'Not new enough'; approves = $true })
        [void](Start-Builder $scene)
        Assert ((Get-Value $scene) -eq 'newer') 'The work was merged in spite of the finding.'
    }
    Test 'a data folder keeps the runs and settings out of the Builder folder' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($bad, $good)
        $data = Join-Path $scene.Path 'data'; New-Item -ItemType Directory -Path $data | Out-Null
        @{ workflow = @{ maxRepairs = 0; maxIterations = 1; maxAttempts = 1 } } | ConvertTo-Json | Set-Content "$data\builder-settings.json"
        [void](Start-Builder $scene -Options '-Once', '-AutoMerge', '-DataFolder', $data)
        Assert (@(Get-ChildItem "$data\runs" -Directory).Count -gt 0 -and @(Get-ChildItem "$data\worktrees" -Directory).Count -gt 0) 'The data folder is empty.'
        Assert (-not (Test-Path "$($scene.Builder)\runs") -and -not (Test-Path "$($scene.Builder)\worktrees")) 'Something was written to the Builder folder.'
        Assert (@(Get-Calls $scene).Count -eq 1 -and (Get-GitHub $scene).cards[0].status -eq 'Blocked') 'The settings in the data folder were not used.'
    }
    Test 'a low finding does not stop a card' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good) -Reviewer @(@{ severity = 'low'; title = 'Style' })
        [void](Start-Builder $scene)
        Assert ((Get-GitHub $scene).cards[0].status -eq 'Done') 'The card is not Done.'
    }
    Test 'a Claude model reviews when the settings name one' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good, @{ files = @{ 'value.txt' = "newer`n" } }) -Reviewer @(@{ severity = 'high'; title = 'Not new enough' }) -Model @{ reviewer = 'claude-test' }
        $log = Start-Builder $scene
        $calls = Get-Calls $scene
        Assert ((@($calls | ForEach-Object { "$($_.role):$($_.model)" }) -join ' ') -match '^implementer:gpt\S+ reviewer:claude-test implementer:gpt\S+ reviewer:claude-test$') "The calls are wrong.`n$log"
        Assert ($calls[2].prompt -match 'Not new enough') 'The finding of Claude did not reach the implementer.'
        Assert ($calls[1].prompt -match 'The value is new') 'Claude did not get the card.'
        Assert ((Get-Value $scene) -eq 'newer') 'The change is not on main.'
    }
    Test 'without an answer from Claude the normal model reviews' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good) -Reviewer @(@{ limit = $true }) -Model @{ reviewer = 'claude-test' }
        $log = Start-Builder $scene
        Assert ((@(Get-Calls $scene | ForEach-Object { "$($_.role):$($_.model)" }) -join ' ') -match '^implementer:gpt\S+ reviewer:claude-test reviewer:gpt\S+$') "The calls are wrong.`n$log"
        Assert ((Get-GitHub $scene).cards[0].status -eq 'Done') "The card is not Done.`n$log"
        Assert ($log -match 'Claude gave no review') 'The log does not say why.'
    }
    Test 'protected files are put back' {
        $cheat = @{ files = @{ 'value.txt' = "bad`n"; 'check.ps1' = "'fine'`n" } }
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($cheat, $good)
        [void](Start-Builder $scene)
        $calls = @(Get-Calls $scene)
        Assert ($calls[1].prompt -match 'protected files: check\.ps1') 'The implementer was not told.'
        Assert ((Get-Value $scene 'check.ps1') -match 'VALUE_IS_BAD') 'The check was changed on main.'
    }
    Test 'a usage limit gives the card back and stops the queue' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @(@{ limit = $true }, $good)
        [void](Start-Builder $scene)
        Assert ((Get-GitHub $scene).cards[0].status -eq 'Approved') 'The card did not go back to the queue.'
        $log = Start-Builder $scene
        Assert ($log -match 'No card will be claimed before' -and @(Get-Calls $scene).Count -eq 1) 'Builder went on during the limit.'
        Remove-Item "$($scene.Builder)\runs\usage-limit-until.txt"
        [void](Start-Builder $scene)
        Assert ((Get-GitHub $scene).cards[0].status -eq 'Done') 'Builder did not continue after the limit.'
    }
    Test 'a broken base branch costs no model call' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good) -Files @{ 'value.txt' = "bad`n" }
        [void](Start-Builder $scene)
        Assert (@(Get-Calls $scene).Count -eq 0) 'A model was called.'
        Assert ((Get-GitHub $scene).cards[0].status -eq 'Approved') 'The card did not go back to the queue.'
    }
    Test 'three failed attempts block the card, the last with the stronger model, and a hint starts again' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($bad, $bad, $bad) -Workflow @{ maxIterations = 1; maxRepairs = 0; cardsPerLaunch = 1 }
        foreach ($attempt in 1..3) { [void](Start-Builder $scene) }
        $strong = (Get-Content -Raw "$root\config\settings.json" | ConvertFrom-Json).model.escalated
        $models = @((Get-Calls $scene).model)
        Assert ($models.Count -eq 3 -and $models[0] -ne $strong -and $models[1] -ne $strong -and $models[2] -eq $strong) "The models were: $($models -join ', ')"
        Assert ((Get-GitHub $scene).cards[0].status -eq 'Blocked') 'The card is not Blocked.'
        Set-Plan $scene -Implementer @($good)
        Edit-GitHub $scene { param($g) $g.cards[0].body += "`n`n## Hint`n`nWrite the word new."; $g.cards[0].status = 'Approved' }
        [void](Start-Builder $scene)
        $last = (Get-Calls $scene) | Where-Object role -EQ 'implementer' | Select-Object -Last 1
        Assert ($last.model -ne $strong) 'The count did not start again.'
        Assert ($last.prompt -match 'Its edits are in the worktree') 'The work of the earlier attempt was thrown away.'
        Assert ((Get-GitHub $scene).cards[0].status -eq 'Done') 'The card is not Done.'
    }
    Test 'work that passed its checks gets time to finish' {
        # The checks of the new work end after the minute of this start is over.
        $slow = @{ 'check.ps1' = "if ((Get-Content -Raw value.txt).Trim() -ne 'new') { exit 0 }`nStart-Sleep -Seconds 62`nexit 0`n" }
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good) -Files $slow -Workflow @{ cardsPerLaunch = 1; batchMinutes = 1; minutesToFinish = 2 }
        $log = Start-Builder $scene
        Assert ($log -match 'this run gets time to finish' -and (Get-GitHub $scene).cards[0].status -eq 'Done') "The finished work was thrown away.`n$log"
    }
    Test 'the priority decides the order' {
        $scene = New-Scene -Cards @((New-Card 1 -Priority 20), (New-Card 2 -Priority 10)) -Implementer @($good) -Workflow @{ cardsPerLaunch = 1 }
        [void](Start-Builder $scene)
        Assert ((Get-GitHub $scene).cards[1].status -eq 'Done') 'Card 2 was not first.'
    }
    Test 'without issue fields a Priority line in the card decides' {
        $text = "Priority: 5`n`n## Acceptance criteria`n`n- [ ] New."
        $scene = New-Scene -Cards @((New-Card 1), (New-Card 2 -Body $text)) -Implementer @($good) -Workflow @{ cardsPerLaunch = 1 }
        Edit-GitHub $scene { param($g) $g.priorityError = "Field 'issueFieldValues' doesn't exist on type 'Issue'" }
        $log = Start-Builder $scene
        Assert ((Get-GitHub $scene).cards[1].status -eq 'Done') "Card 2 was not first.`n$log"
    }
    Test 'another error in the priorities is not hidden' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good)
        Edit-GitHub $scene { param($g) $g.priorityError = 'HTTP 502: Bad Gateway' }
        $log = Start-Builder $scene
        Assert ($log -match '502' -and @(Get-Calls $scene).Count -eq 0) 'Builder went on without the order of the cards.'
    }
    Test 'Builder asks again when GitHub gets too many calls' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good) -Workflow @{ githubWaitSeconds = 0 }
        Edit-GitHub $scene { param($g) $g.refusals = 3 }
        $log = Start-Builder $scene
        Assert ((Get-GitHub $scene).cards[0].status -eq 'Done') "The card was not built.`n$log"
    }
    Test 'Builder gives up when GitHub keeps refusing' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good) -Workflow @{ githubWaitSeconds = 0 }
        Edit-GitHub $scene { param($g) $g.refusals = 1000 }
        $log = Start-Builder $scene
        Assert ($log -match 'rate limit exceeded' -and @(Get-Calls $scene).Count -eq 0) 'Builder did not stop.'
    }
    Test 'planned cards wait for their prerequisites' {
        $text = "## Acceptance criteria`n`n- [ ] New.`n`n## Prerequisites`n`n- #{0}"
        $scene = New-Scene -Cards @((New-Card 1 -Status 'Done' -State 'CLOSED'), (New-Card 2 -Status 'Backlog' -Body ($text -f 3)), (New-Card 3 -Status 'Backlog' -Body ($text -f 1))) -Implementer @($good) -Workflow @{ cardsPerLaunch = 1 }
        [void](Start-Builder $scene -Options '-Once', '-AutoMerge', '-ReleasePlanned')
        $github = Get-GitHub $scene
        Assert ($github.cards[2].status -eq 'Done' -and $github.cards[1].status -eq 'Backlog') "The order was: $($github.history -join ', ')"
    }
    Test 'a card without acceptance criteria is skipped' {
        $scene = New-Scene -Cards @(New-Card 1 -Body 'Make it nice.')
        $log = Start-Builder $scene
        Assert ($log -match 'Skipping #1' -and @(Get-Calls $scene).Count -eq 0) 'The card was not skipped.'
    }
    Test 'your own uncommitted work is left alone' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good)
        'mine' | Set-Content "$($scene.Project)\value.txt"
        [void](Start-Builder $scene)
        Assert ((Get-Content "$($scene.Project)\value.txt") -eq 'mine' -and @(Get-Calls $scene).Count -eq 0) 'Builder started anyway.'
    }
    Test 'changes in line endings only are not part of the work' {
        $edit = @{ files = @{ 'value.txt' = "new`n"; 'made.import' = "one`r`ntwo`r`n" } }
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($edit) -Files @{ 'made.import' = "one`ntwo`n" } -Config @{ lineEndingNoise = @('*.import') }
        [void](Start-Builder $scene)
        Assert ((git -C $scene.Remote diff --name-only 'main^1' main | Out-String).Trim() -eq 'value.txt') 'Another file was changed as well.'
    }
    # The stand-in for the pictures writes the next time from a list. The order is: before the
    # change, after it, a round that is not used, and then new and old in turns.
    foreach ($case in @(
        @{ Name = 'one disturbed speed measurement does not count'; Times = 10, 12, 10, 10, 10, 19, 10, 10, 10; Calls = 9; Difference = '0\.0' }
        @{ Name = 'a real slowdown is still seen after a disturbed measurement'; Times = 10, 12, 10, 13, 10, 13, 19, 13, 10; Calls = 9; Difference = '3\.0' }
        @{ Name = 'steady speed measurements are taken twice'; Times = 10, 12, 10, 13, 10, 13, 10; Calls = 7; Difference = '3\.0' }
    )) {
        Test $case.Name {
            $pictures = "`$file = `"`$env:BUILDER_TEST_STATE\times.json`"; `$times = @(Get-Content -Raw `$file | ConvertFrom-Json)`n" +
                "New-Item -ItemType Directory -Force out | Out-Null; Set-Content out/start.png x`n" +
                "@{ views = @(@{ name = 'start'; gpuMs = `$times[0] }) } | ConvertTo-Json -Depth 5 | Set-Content out/views.json`n" +
                "ConvertTo-Json @(`$times | Select-Object -Skip 1) | Set-Content `$file; Add-Content `"`$env:BUILDER_TEST_STATE\calls.txt`" x`n"
            $body = "## Goal`n`nChange the value.`n`n## Acceptance criteria`n`n- [ ] No view is more than 1 ms slower.`n`n## Visual check`n`n- start"
            $scene = New-Scene -Cards @(New-Card 1 -Body $body) -Implementer @($good) -Files @{ 'pictures.ps1' = $pictures; '.gitignore' = "out/`n" } -Config @{
                capture = @{ command = 'pwsh'; arguments = @('-NoProfile', '-File', 'pictures.ps1'); outputDirectory = 'out' }
                speedCheck = @{ milliseconds = 1.0; prepare = @() }
            }
            ConvertTo-Json $case.Times | Set-Content "$($scene.Path)\times.json"
            $log = Start-Builder $scene
            $calls = @(Get-Content "$($scene.Path)\calls.txt").Count
            Assert ($calls -eq $case.Calls) "The speed was measured $calls times.`n$log"
            $review = @(Get-Calls $scene | Where-Object role -eq 'reviewer')[0].prompt
            Assert ($review -match "`"differenceMs`": $($case.Difference)") "The reviewer got other numbers.`n$review"
        }
    }
    # Nine views: only "v1" gets slower. In the second case five of them do, so all are measured.
    foreach ($case in @(
        @{ Name = 'only the views in doubt and three others are measured again'; Slower = 1; Asked = 4; Differences = 4 }
        @{ Name = 'all views are measured again when many look slower'; Slower = 5; Asked = 0; Differences = 9 }
    )) {
        Test $case.Name {
            $pictures = "New-Item -ItemType Directory -Force out | Out-Null; Set-Content out/start.png x`n" +
                "`$asked = @(`"`$env:BUILDER_TEST_VIEWS`" -split ',' | Where-Object { `$_ })`n" +
                "Add-Content `"`$env:BUILDER_TEST_STATE\asked.txt`" `$asked.Count`n" +
                "`$new = (Get-Content -Raw value.txt) -match 'new'`n" +
                "@{ views = @(1..9 | Where-Object { `$asked.Count -eq 0 -or `"v`$_`" -in `$asked } | ForEach-Object { @{ name = `"v`$_`"; gpuMs = 10 + `$(if (`$new -and `$_ -le $($case.Slower)) { 3 } else { 0 }) } }) } | ConvertTo-Json -Depth 5 | Set-Content out/views.json`n"
            $body = "## Goal`n`nChange the value.`n`n## Acceptance criteria`n`n- [ ] No view is more than 1 ms slower.`n`n## Visual check`n`n- start"
            $scene = New-Scene -Cards @(New-Card 1 -Body $body) -Implementer @($good) -Files @{ 'pictures.ps1' = $pictures; '.gitignore' = "out/`n" } -Config @{
                capture = @{ command = 'pwsh'; arguments = @('-NoProfile', '-File', 'pictures.ps1'); outputDirectory = 'out' }
                speedCheck = @{ milliseconds = 1.0; viewsVariable = 'BUILDER_TEST_VIEWS'; prepare = @() }
            }
            $log = Start-Builder $scene
            $asked = @(Get-Content "$($scene.Path)\asked.txt")
            Assert (($asked -join ' ') -eq (@(0, 0) + @($case.Asked) * 5 -join ' ')) "The numbers of views asked for were $($asked -join ' ').`n$log"
            $review = @(Get-Calls $scene | Where-Object role -eq 'reviewer')[0].prompt
            Assert ([regex]::Matches($review, '"differenceMs"').Count -eq $case.Differences -and $review -match '"view": "v1",\s+"beforeMs": 10[.0]*,\s+"afterMs": 13[.0]*') "The reviewer got other numbers.`n$review"
        }
    }
    Test 'over the limit for the whole program, a change that adds cost is sent back' {
        $pictures = "`$file = `"`$env:BUILDER_TEST_STATE\times.json`"; `$times = @(Get-Content -Raw `$file | ConvertFrom-Json)`n" +
            "New-Item -ItemType Directory -Force out | Out-Null; Set-Content out/start.png x`n" +
            "@{ views = @(@{ name = 'start'; gpuMs = `$times[0] }) } | ConvertTo-Json -Depth 5 | Set-Content out/views.json`n" +
            "ConvertTo-Json @(`$times | Select-Object -Skip 1) | Set-Content `$file`n"
        $body = "## Goal`n`nChange the value.`n`n## Acceptance criteria`n`n- [ ] The value is new.`n`n## Visual check`n`n- start"
        # The card itself allows 5 ms, so only the limit of 11 ms for everything can stop it.
        $scene = New-Scene -Cards @(New-Card 1 -Body $body) -Implementer @($good) -Workflow @{ maxIterations = 1; maxAttempts = 1 } -Files @{ 'pictures.ps1' = $pictures; '.gitignore' = "out/`n" } -Config @{
            capture = @{ command = 'pwsh'; arguments = @('-NoProfile', '-File', 'pictures.ps1'); outputDirectory = 'out' }
            speedCheck = @{ milliseconds = 5.0; maxAverageMilliseconds = 11; prepare = @() }
        }
        ConvertTo-Json @(10, 12, 10, 12, 10, 12, 10) | Set-Content "$($scene.Path)\times.json"
        $log = Start-Builder $scene
        $github = Get-GitHub $scene
        Assert ($github.cards[0].status -ne 'Done') "The slow change was merged.`n$log"
        Assert ($github.comments[0].body -match 'whole is too slow') "The comment does not say why.`n$($github.comments[0].body)"
    }
    $patch = "diff --git a/value.txt b/value.txt`n--- a/value.txt`n+++ b/value.txt`n@@ -1 +1 @@`n-{0}`n+new`n"
    $finished = "## Goal`n`nChange the value.`n`n## Acceptance criteria`n`n- [ ] The value is new.`n`n## Finished code`n`n``````diff`n{0}``````"
    Test 'finished code in the card needs no implementer, and the normal model reviews it' {
        $scene = New-Scene -Cards @(New-Card 1 -Body ($finished -f ($patch -f 'old'))) -Model @{ reviewer = 'claude-test' }
        $log = Start-Builder $scene
        Assert ((Get-Value $scene) -eq 'new') "The code of the card is not on main.`n$log"
        Assert ((@(Get-Calls $scene | ForEach-Object { "$($_.role):$($_.model)" }) -join ' ') -match '^reviewer:gpt\S+$') "The calls are wrong.`n$log"
    }
    Test 'finished code that does not fit any more goes to the implementer' {
        $scene = New-Scene -Cards @(New-Card 1 -Body ($finished -f ($patch -f 'something else'))) -Implementer @($good)
        $log = Start-Builder $scene
        Assert ((Get-Value $scene) -eq 'new') "The change is not on main.`n$log"
        Assert (@(Get-Calls $scene)[0].prompt -match 'could not be applied by itself') 'The implementer did not hear about it.'
    }
    # Counts how often the checks ran.
    $counting = "Add-Content `"`$env:BUILDER_TEST_STATE\checks.txt`" x`nif ((Get-Content -Raw value.txt) -match 'bad') { 'VALUE_IS_BAD'; exit 1 }`n'fine'`n"
    function Get-CheckCount($Scene) { @(Get-Content "$($Scene.Path)\checks.txt").Count }
    # A card whose finished code makes one new file, or changes value.txt.
    function New-FinishedCard([int] $Number, [string] $Word, [string] $File = '', [string] $Status = 'Approved', [string] $After = '') {
        $code = if ($File) { "diff --git a/$File b/$File`nnew file mode 100644`n--- /dev/null`n+++ b/$File`n@@ -0,0 +1 @@`n+$Word`n" } else { "diff --git a/value.txt b/value.txt`n--- a/value.txt`n+++ b/value.txt`n@@ -1 +1 @@`n-old`n+$Word`n" }
        $body = $finished -f $code
        if ($After) { $body += "`n`n## Prerequisites`n`n- #$After" }
        return New-Card $Number -Body $body -Status $Status
    }
    Test 'a version that has just passed is not tested again' {
        $scene = New-Scene -Cards @((New-Card 1), (New-Card 2)) -Implementer @($good, @{ files = @{ 'value.txt' = "newer`n" } }) -Files @{ 'check.ps1' = $counting } -Workflow @{ cardsPerLaunch = 1; testedVersionHours = 24 }
        [void](Start-Builder $scene)
        Assert ((Get-CheckCount $scene) -eq 2) "The first card needed $(Get-CheckCount $scene) test rounds."
        $log = Start-Builder $scene
        Assert ((Get-CheckCount $scene) -eq 3 -and (Get-Value $scene) -eq 'newer') "Both cards needed $(Get-CheckCount $scene) test rounds.`n$log"
    }
    Test 'a version with somebody else''s change is tested first' {
        $scene = New-Scene -Cards @((New-Card 1), (New-Card 2)) -Implementer @($good, @{ files = @{ 'other.txt' = "x`n" } }) -Files @{ 'check.ps1' = $counting } -Workflow @{ cardsPerLaunch = 1; testedVersionHours = 24 }
        [void](Start-Builder $scene)
        git -C $scene.Project pull -q 2>&1 | Out-Null
        'bad' | Set-Content "$($scene.Project)\value.txt"
        git -C $scene.Project commit -qam 'By hand'; git -C $scene.Project push -q 2>&1 | Out-Null
        $log = Start-Builder $scene
        Assert ((Get-GitHub $scene).cards[1].status -eq 'Approved' -and @(Get-Calls $scene | Where-Object role -EQ 'implementer').Count -eq 1) "The broken version was not noticed.`n$log"
    }
    Test 'an old test result does not count' {
        $scene = New-Scene -Cards @((New-Card 1), (New-Card 2)) -Implementer @($good, @{ files = @{ 'value.txt' = "newer`n" } }) -Files @{ 'check.ps1' = $counting } -Workflow @{ cardsPerLaunch = 1; testedVersionHours = 24 }
        [void](Start-Builder $scene)
        $file = "$($scene.Builder)\runs\tested-versions.txt"
        Get-Content $file | ForEach-Object { "$(($_ -split ' ')[0]) $([datetime]::UtcNow.AddHours(-25).ToString('o'))" } | Set-Content "$file.new"; Move-Item -Force "$file.new" $file
        [void](Start-Builder $scene)
        Assert ((Get-CheckCount $scene) -eq 4) "There were $(Get-CheckCount $scene) test rounds."
    }
    Test 'without the setting every card starts with the checks' {
        $scene = New-Scene -Cards @((New-Card 1), (New-Card 2)) -Implementer @($good, @{ files = @{ 'value.txt' = "newer`n" } }) -Files @{ 'check.ps1' = $counting } -Workflow @{ cardsPerLaunch = 1 }
        [void](Start-Builder $scene); [void](Start-Builder $scene)
        Assert ((Get-CheckCount $scene) -eq 4) "There were $(Get-CheckCount $scene) test rounds."
    }
    Test 'cards with finished code share one run' {
        # Card 4 needs card 3, which is in the same bundle. Card 2 has no finished code.
        $scene = New-Scene -Cards @((New-FinishedCard 1 'new'), (New-Card 2 -Status 'Backlog'), (New-FinishedCard 3 'three' 'three.txt' 'Backlog' 1), (New-FinishedCard 4 'four' 'four.txt' 'Backlog' 3), (New-FinishedCard 5 'five' 'five.txt')) -Files @{ 'check.ps1' = $counting } -Workflow @{ cardsPerLaunch = 1; cardsPerBundle = 3 }
        $log = Start-Builder $scene -Options '-Once', '-AutoMerge', '-ReleasePlanned'
        $github = Get-GitHub $scene
        Assert ((@($github.cards.status) -join ' ') -eq 'Done Backlog Done Done Approved') "The cards are: $(@($github.cards.status) -join ' ')`n$log"
        Assert ((Get-Value $scene) -eq 'new' -and (Get-Value $scene 'three.txt') -eq 'three' -and (Get-Value $scene 'four.txt') -eq 'four') 'Not all code is on main.'
        Assert (@($github.pulls).Count -eq 1 -and @($github.cards | Where-Object state -EQ 'CLOSED').Count -eq 3) 'The pull request does not close all cards.'
        Assert ((Get-CheckCount $scene) -eq 2 -and @(Get-Calls $scene).Count -eq 1) 'The cards did not share the checks and the review.'
        Assert (@(Get-Calls $scene)[0].prompt -match 'Card #1' -and @(Get-Calls $scene)[0].prompt -match 'Card #4') 'The reviewer did not get all cards.'
        Assert (@($github.comments | Where-Object body -Match 'together with card #1').Count -eq 2) 'The other cards have no comment.'
    }
    Test 'without the setting every card has a run of its own' {
        $scene = New-Scene -Cards @((New-FinishedCard 1 'new'), (New-FinishedCard 2 'two' 'two.txt')) -Workflow @{ cardsPerLaunch = 1 }
        [void](Start-Builder $scene)
        Assert ((@((Get-GitHub $scene).cards.status) -join ' ') -eq 'Done Approved') 'The cards were built together.'
    }
    Test 'a bundle that fails the checks is split, and the cards run alone' {
        $scene = New-Scene -Cards @((New-FinishedCard 1 'one' 'one.txt'), (New-FinishedCard 2 'bad' '' 'Backlog' 9), (New-FinishedCard 3 'three' 'three.txt'), (New-Card 9 -Status 'Done' -State 'CLOSED')) -Files @{ 'check.ps1' = $counting } -Implementer @($good) -Workflow @{ cardsPerLaunch = 1; cardsPerBundle = 3; maxRepairs = 0; maxIterations = 1 }
        $log = Start-Builder $scene -Options '-Once', '-AutoMerge', '-ReleasePlanned'
        Assert ((@((Get-GitHub $scene).cards.status) -join ' ') -eq 'Done Backlog Approved Done') "The cards are: $(@((Get-GitHub $scene).cards.status) -join ' ')`n$log"
        Assert ((Get-Value $scene) -eq 'old' -and (Get-Value $scene 'one.txt') -eq 'one') 'The wrong code is on main.'
        Assert (@(git -C $scene.Remote ls-tree --name-only main) -notcontains 'three.txt') 'The code of a card that left the bundle is on main.'
        $log = Start-Builder $scene -Options '-Once', '-AutoMerge', '-ReleasePlanned'
        Assert ((@((Get-GitHub $scene).cards.status) -join ' ') -eq 'Done Backlog Done Done' -and $log -notmatch 'joins this run') "Card 3 did not run alone.`n$log"
    }
    Test 'a bundle that the reviewer refuses is split' {
        $scene = New-Scene -Cards @((New-FinishedCard 1 'one' 'one.txt'), (New-FinishedCard 2 'two' 'two.txt')) -Reviewer @(@{ severity = 'high'; title = 'Two is wrong' }) -Workflow @{ cardsPerLaunch = 1; cardsPerBundle = 3; maxIterations = 1 }
        $log = Start-Builder $scene
        Assert ((@((Get-GitHub $scene).cards.status) -join ' ') -eq 'Done Approved') "The cards are: $(@((Get-GitHub $scene).cards.status) -join ' ')`n$log"
        Assert (@(Get-Calls $scene).Count -eq 2 -and @(Get-Calls $scene)[1].prompt -notmatch 'Card #2') 'The first card was not reviewed alone.'
        Assert (@(git -C $scene.Remote ls-tree --name-only main) -notcontains 'two.txt') 'The refused code is on main.'
    }
    Test 'code that does not fit on top stays out of the bundle' {
        $scene = New-Scene -Cards @((New-FinishedCard 1 'new'), (New-FinishedCard 2 'other'), (New-FinishedCard 3 'three' 'three.txt')) -Workflow @{ cardsPerLaunch = 1; cardsPerBundle = 3 }
        $log = Start-Builder $scene
        Assert ((@((Get-GitHub $scene).cards.status) -join ' ') -eq 'Done Approved Done' -and (Get-Value $scene) -eq 'new') "The cards are: $(@((Get-GitHub $scene).cards.status) -join ' ')`n$log"
    }
    Test 'a bundle that was cut off starts again from the cards' {
        $scene = New-Scene -Cards @((New-FinishedCard 1 'one' 'one.txt'), (New-FinishedCard 2 'two' 'two.txt')) -Reviewer @(@{ limit = $true }) -Workflow @{ cardsPerLaunch = 1; cardsPerBundle = 3 }
        $log = Start-Builder $scene
        Assert ((@((Get-GitHub $scene).cards.status) -join ' ') -eq 'Approved Approved') "The cards are: $(@((Get-GitHub $scene).cards.status) -join ' ')`n$log"
        Remove-Item "$($scene.Builder)\runs\usage-limit-until.txt"
        # As if the computer went off in the middle of the run.
        Remove-Item "$($scene.Builder)\runs\*\final.json"
        Edit-GitHub $scene { param($g) $g.cards[1].status = 'In progress' }
        $log = Start-Builder $scene
        Assert ((@((Get-GitHub $scene).cards.status) -join ' ') -eq 'Done Done' -and $log -match "went back to 'Approved'" -and $log -notmatch 'Continuing from the work') "The cards are: $(@((Get-GitHub $scene).cards.status) -join ' ')`n$log"
    }
    Test 'extra rules of the project reach the implementer, letters like æøå too' {
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good) -Config @{ implementerRules = @('Skriv på dansk: æøå.') }
        [void](Start-Builder $scene)
        Assert (@(Get-Calls $scene)[0].prompt -match '- Skriv på dansk: æøå\.') 'The rule is missing.'
        Assert (@(Get-Calls $scene)[0].prompt -notmatch '\{\{') 'A place in the prompt was not filled in.'
    }
    Test 'a check that is stopped tells how far it came' {
        $slow = @{ 'check.ps1' = "'FIRST_PART_FINE'`nif ((Get-Content -Raw value.txt) -match 'new') { [Console]::Out.Flush(); Start-Sleep 60 }`n" }
        $scene = New-Scene -Cards @(New-Card 1) -Implementer @($good, $good) -Files $slow -Workflow @{ gateTimeoutSeconds = 5; maxIterations = 1; maxRepairs = 1; cardsPerLaunch = 1 }
        [void](Start-Builder $scene)
        $repair = @(Get-Calls $scene)[1].prompt
        Assert ($repair -match 'timed out after 5 seconds' -and $repair -match 'FIRST_PART_FINE') "The implementer does not see how far the check came.`n$repair"
    }
    Test 'the usage report counts each call once' {
        $data = Join-Path $work 'usage'
        New-Item -ItemType Directory -Force -Path "$data\runs\r1\iteration-01", "$data\sessions\my-app" | Out-Null
        '{"type":"turn.completed","usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":50}}' | Set-Content "$data\runs\r1\iteration-01\implementer-1.stdout.jsonl"
        '{"type":"result","modelUsage":{"claude-test":{}},"usage":{"input_tokens":2,"cache_creation_input_tokens":300,"cache_read_input_tokens":7,"output_tokens":20}}' | Set-Content "$data\runs\r1\iteration-01\reviewer-claude.stdout.jsonl"
        # The same answer is written twice, as Claude Code does.
        $line = '{"type":"assistant","timestamp":"' + (Get-Date).ToUniversalTime().ToString('o') + '","message":{"id":"msg_1","model":"claude-test","usage":{"input_tokens":1,"cache_creation_input_tokens":80,"cache_read_input_tokens":900,"output_tokens":33}}}'
        $line, $line | Set-Content "$data\sessions\my-app\s.jsonl"
        $report = & pwsh -NoProfile -File "$root\Get-Usage.ps1" -DataFolder $data -Sessions '*app*' -SessionRoot "$data\sessions" 2>&1 | Out-String
        Assert ($report -match 'implementer\s+unknown\s+1\s+600\s+400\s+50') "The implementer is wrong.`n$report"
        Assert ($report -match 'reviewer\s+claude-test\s+1\s+302\s+7\s+20') "The reviewer is wrong.`n$report"
        Assert ($report -match 'assistant\s+claude-test\s+1\s+81\s+900\s+33') "The assistant is wrong.`n$report"
    }
    Test 'the news is told once' {
        $data = Join-Path $work 'news'
        $run = "$data\runs\20260101-000000-aaaaaaaa"; $next = "$data\runs\20260101-000100-bbbbbbbb"
        New-Item -ItemType Directory -Force -Path $run, $next | Out-Null
        '{"status":"merged","issue":1,"pullRequest":"old"}' | Set-Content "$run\final.json"
        'No approved actionable issue is waiting.' | Set-Content "$data\start.log"
        $look = { & pwsh -NoProfile -File "$root\Wait-ForNews.ps1" -DataFolder $data -LogFile "$data\start.log" -EverySeconds 1 2>&1 | Out-String }
        '{"status":"blocked","issue":2,"review":{"summary":"The door is missing"}}' | Set-Content "$next\final.json"
        Set-Content "$data\runs\news-told.txt" '20260101-000000-aaaaaaaa'
        $first = & $look
        Assert ($first -match 'Card #2 blocked: The door is missing' -and $first -match 'No approved card is ready' -and $first -notmatch 'Card #1') "The news is: $first"
        # The next run did nothing for two hours.
        $last = "$data\runs\20260101-000200-cccccccc"
        New-Item -ItemType Directory -Path $last | Out-Null
        'working' | Set-Content "$last\a.log"; 'Running the project checks.' | Set-Content "$data\start.log"
        foreach ($file in "$last\a.log", "$data\start.log") { (Get-Item $file).LastWriteTime = (Get-Date).AddHours(-2) }
        $second = & $look
        Assert ($second -match 'Nothing changed for 45 minutes' -and $second -notmatch 'Card #' -and $second -notmatch 'No card was merged') "The news is: $second"
        # Builder is busy, but the last merge was three hours ago. That is told once.
        'busy' | Set-Content "$last\a.log"; (Get-Item "$run\final.json").LastWriteTime = (Get-Date).AddHours(-3)
        $third = & $look
        Assert ($third -match 'No card was merged for 1\d\d minutes' -and $third -notmatch 'Nothing changed') "The news is: $third"
        $fourth = & pwsh -NoProfile -File "$root\Wait-ForNews.ps1" -DataFolder $data -LogFile "$data\start.log" -EverySeconds 1 -MaxMinutes 1 2>&1 | Out-String
        Assert ($fourth -match 'No news') "The news is: $fourth"
    }
    Test 'CheckOnly explains a wrong status name' {
        $scene = New-Scene -Cards @(New-Card 1)
        Assert ((Start-Builder $scene -Options '-CheckOnly') -match 'setup check passed') 'A correct setup did not pass.'
        $file = "$($scene.Project)\.builder\config.json"
        (Get-Content -Raw $file).Replace('"Approved"', '"Ready"') | Set-Content $file
        Assert ((Start-Builder $scene -Options '-CheckOnly') -match "status 'Ready' is not an option") 'The wrong name was not reported.'
    }
    if ($null -ne $dotnet) {
        Test 'quick compile finds errors in C#' {
            $env:PATH += ";$(Split-Path -Parent $dotnet.Source)"
            $files = @{ 'Shop.csproj' = '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net' + (& dotnet --version).Split('.')[0] + '.0</TargetFramework></PropertyGroup></Project>'; 'Program.cs' = "System.Console.WriteLine(1);`n"; 'check.ps1' = "dotnet build --nologo -v quiet`nexit `$LASTEXITCODE`n" }
            $edit = @{ files = @{ 'Program.cs' = "System.Console.WriteLine(oops);`n" }; run = "powershell -NoProfile -File .fast/compile/compile.ps1 | Set-Content `$env:BUILDER_TEST_STATE\compile.txt; 'System.Console.WriteLine(2);' | Set-Content Program.cs; powershell -NoProfile -File .fast/compile/compile.ps1 | Add-Content `$env:BUILDER_TEST_STATE\compile.txt" }
            $scene = New-Scene -Cards @(New-Card 1) -Implementer @($edit) -Files $files -Config @{ quickCompile = @{ directory = '.fast/compile' } }
            $log = Start-Builder $scene
            Assert (@(Get-Calls $scene)[0].prompt -match 'Command: powershell -NoProfile -File \.fast/compile/compile\.ps1') "The command was not offered.`n$log"
            $said = Get-Content -Raw "$($scene.Path)\compile.txt"
            Assert ($said -match 'CS0103' -and $said -match 'COMPILES') "The compiler said: $said"
        }
    } else { Write-Host 'SKIP  quick compile finds errors in C# (dotnet is not installed)' }
} finally {
    $env:PATH = $savedPath
    foreach ($name in $changed) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    if ($Keep -or $failed.Count) { Write-Host "Files of the tests: $work" }
    else { Remove-Item -Recurse -Force -LiteralPath $work -ErrorAction SilentlyContinue }
}
Write-Host "$($count - $failed.Count) of $count tests passed."
exit ([int]($failed.Count -gt 0 -or $count -eq 0))
