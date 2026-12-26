# Stands in for the GitHub command line tool during tests. It keeps the cards in a JSON file
# and merges pull requests in a local repository. It never uses the network.
$ErrorActionPreference = 'Stop'
$state = $env:BUILDER_TEST_STATE
$path = Join-Path $state 'github.json'
$github = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
$shop = "shop-$(Split-Path -Leaf $state)"
$remote = Join-Path $state "remotes\example\$shop.git"
$words = @($args | ForEach-Object { [string]$_ })
# The value that follows an option, such as --body-file.
function Option([string] $Name) { $at = [array]::IndexOf($words, $Name); if ($at -ge 0) { $words[$at + 1] } }
# Writes the cards back, so that the next call sees the change.
function Save { $github | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path -Encoding utf8 }
# GitHub refuses the next calls, as it does after too many of them.
if ($github.refusals -gt 0) {
    $github.refusals--
    Save
    [Console]::Error.WriteLine('GraphQL: API rate limit exceeded for user ID 1.')
    exit 1
}
function Card([int] $Number) { $github.cards | Where-Object number -EQ $Number }
function Url([int] $Number) { "https://github.com/example/$shop/issues/$Number" }

# Only the commands that Builder uses are here. Any other one is an error, so a new command
# in Builder cannot go unnoticed.
switch ("$($words[0]) $($words[1])") {
    'auth status' { 'Logged in to a stand-in.' }
    'project field-list' {
        @{ fields = @(@{ name = 'Status'; options = @('Backlog', 'Approved', 'In progress', 'Blocked', 'Done' | ForEach-Object { @{ name = $_ } }) }) } | ConvertTo-Json -Depth 5
    }
    'project item-list' {
        $items = @($github.cards | ForEach-Object { @{ status = $_.status; content = @{ type = 'Issue'; number = $_.number; title = $_.title; body = $_.body; repository = "example/$shop"; url = (Url $_.number) } } })
        @{ items = $items } | ConvertTo-Json -Depth 5
    }
    'project item-edit' {
        $card = Card ([int]((Option '--url') -split '/')[-1])
        $card.status = Option '--value'
        $github.history += "#$($card.number) $($card.status)"
        Save
    }
    'issue view' {
        $card = Card ([int]$words[2])
        @{ number = $card.number; title = $card.title; body = $card.body; url = (Url $card.number); state = $card.state; labels = @($card.labels | ForEach-Object { @{ name = $_ } }) } | ConvertTo-Json -Depth 5
    }
    'issue comment' {
        $github.comments += @{ number = [int]$words[2]; body = (Get-Content -Raw -LiteralPath (Option '--body-file')) }
        Save
    }
    'api graphql' {
        if ($github.priorityError) { [Console]::Error.WriteLine($github.priorityError); exit 1 }
        $github.cards | Where-Object { $null -ne $_.priority } | ForEach-Object { "$($_.number) $($_.priority)" }
    }
    'pr create' {
        $body = Get-Content -Raw -LiteralPath (Option '--body-file')
        $github.pulls += @{ number = @($github.pulls).Count + 1; head = (Option '--head'); body = $body; state = 'OPEN' }
        Save
        "https://github.com/example/$shop/pull/$(@($github.pulls).Count)"
    }
    'pr merge' {
        $pull = $github.pulls[[int]($words[2] -split '/')[-1] - 1]
        # GitHub refuses the merge when the branch has changed since. So does this.
        $head = git -C $remote rev-parse "refs/heads/$($pull.head)"
        if ($head -ne (Option '--match-head-commit')) { [Console]::Error.WriteLine('The head commit is another one.'); exit 1 }
        $merge = git -C $remote -c user.name=Test -c user.email=test@example.com commit-tree "$head^{tree}" -p refs/heads/main -p $head -m 'Merge pull request'
        git -C $remote update-ref refs/heads/main $merge
        $pull.state = 'MERGED'
        if ($pull.body -match 'Closes #(\d+)') { (Card ([int]$Matches[1])).state = 'CLOSED' }
        Save
    }
    'pr view' { $github.pulls[[int]($words[2] -split '/')[-1] - 1].state }
    default { [Console]::Error.WriteLine("The stand-in does not know: gh $($words -join ' ')"); exit 2 }
}
exit 0
