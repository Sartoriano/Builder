<#
.SYNOPSIS
Makes a GitHub Project board for Builder and the configuration file of your project.

.DESCRIPTION
It makes a private board with the field "Agent queue", links it to your repository,
adds the label "agent-planned", and writes .builder/config.json if there is none yet.
Nothing that exists is changed or removed. Without -Yes it only says what it would do.

.EXAMPLE
pwsh -File New-Board.ps1 -ProjectRoot C:\code\my-app
pwsh -File New-Board.ps1 -ProjectRoot C:\code\my-app -Yes
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ProjectRoot,
    [string] $Title = '',
    [switch] $Yes
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Runs a program and stops when it reports an error. PowerShell itself would go on.
function Invoke-Tool([string] $Tool, [string[]] $Arguments) {
    $output = & $Tool @Arguments 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "$Tool $($Arguments[0..1] -join ' ') failed: $($output.Trim())" }
    return $output.Trim()
}

foreach ($tool in 'git', 'gh') { if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Install $tool first." } }
$root = (Resolve-Path -LiteralPath $ProjectRoot).Path
$configPath = Join-Path $root '.builder\config.json'
if (Test-Path -LiteralPath $configPath) { throw "This project already has a configuration: $configPath" }
Push-Location $root
try {
    # Ask GitHub which repository this folder belongs to.
    $repository = Invoke-Tool 'gh' @('repo', 'view', '--json', 'nameWithOwner,defaultBranchRef') | ConvertFrom-Json
    $owner, $name = $repository.nameWithOwner -split '/'
    if (-not $repository.defaultBranchRef.name) { throw 'The repository on GitHub is empty. Push your first commit, then try again.' }
    if (-not $Title) { $Title = "$name queue" }
    # Without -Yes: only say what would happen.
    if (-not $Yes) {
        Write-Host "Repository: $owner/$name, branch $($repository.defaultBranchRef.name)"
        Write-Host "This would make the private board '$Title', the label 'agent-planned' and $configPath."
        Write-Host 'Run it again with -Yes to do it.'
        return
    }
    # A new board is private. The field "Agent queue" is what Builder reads. The field "Status"
    # that every GitHub board has is left alone.
    $board = Invoke-Tool 'gh' @('project', 'create', '--owner', $owner, '--title', $Title, '--format', 'json') | ConvertFrom-Json
    [void](Invoke-Tool 'gh' @('project', 'field-create', [string]$board.number, '--owner', $owner, '--name', 'Agent queue', '--data-type', 'SINGLE_SELECT', '--single-select-options', 'Backlog,Approved,In progress,Blocked,Done'))
    [void](Invoke-Tool 'gh' @('project', 'link', [string]$board.number, '--owner', $owner, '--repo', $name))
    # The label marks cards that Builder may start by itself, with -ReleasePlanned.
    $labels = @(Invoke-Tool 'gh' @('label', 'list', '--repo', "$owner/$name", '--limit', '500', '--json', 'name') | ConvertFrom-Json)
    if ('agent-planned' -notin @($labels | ForEach-Object { $_.name })) {
        [void](Invoke-Tool 'gh' @('label', 'create', 'agent-planned', '--repo', "$owner/$name", '--description', 'Builder may start this card by itself', '--color', '1D76DB'))
    }
    # Fill in the example configuration. The checks (gates) are different in every project, so
    # you add them yourself.
    $config = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'config\project.example.json') | ConvertFrom-Json
    $config.repository.owner = $owner; $config.repository.name = $name; $config.repository.baseBranch = $repository.defaultBranchRef.name
    $config.githubProject.owner = $owner; $config.githubProject.number = [int]$board.number
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $configPath) | Out-Null
    $config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $configPath -Encoding utf8
    Write-Host "Board: $($board.url)"
    Write-Host "Configuration: $configPath"
    Write-Host 'Now write the command that runs your tests under "gates" in that file, commit it and push it.'
} finally { Pop-Location }
