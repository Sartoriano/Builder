# Stands in for Claude Code during tests, as the reviewer. The test writes down beforehand
# what the next reviewer does, in the same list as for Codex. No model is called.
$ErrorActionPreference = 'Stop'
$words = @($args | ForEach-Object { [string]$_ })
function Option([string] $Name) { $at = [array]::IndexOf($words, $Name); if ($at -ge 0) { $words[$at + 1] } }
if ((Option '--tools') -ne '') { [Console]::Error.WriteLine('The reviewer must not have tools.'); exit 3 }
$reader = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false))
$message = $reader.ReadToEnd() | ConvertFrom-Json
$prompt = [string]@($message.message.content)[-1].text
$path = Join-Path $env:BUILDER_TEST_STATE 'codex.json'
$plan = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
$plan.calls += @{ role = 'reviewer'; model = (Option '--model'); prompt = $prompt }
$step = @($plan.reviewer)[0]
$plan.reviewer = @($plan.reviewer | Select-Object -Skip 1)
$plan | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path -Encoding utf8

if ($null -ne $step -and $step.PSObject.Properties['limit']) {
    '{"type":"result","subtype":"success","is_error":true,"result":"You''ve hit your session limit"}'
    exit 1
}
$answer = @{ verdict = 'approved'; summary = 'Fine.'; requirements = @(); findings = @(); humanReviewFocus = @() }
if ($null -ne $step) {
    $answer.verdict = 'changes_requested'
    $answer.findings = @(@{ id = 'F1'; severity = $step.severity; title = $step.title; file = 'value.txt'; line = 1; explanation = 'Seen by the test.'; suggestedFix = 'Fix it.' })
}
'{"type":"system","subtype":"init"}'
'{"subtype":"success","is_error":false,"type":"result","structured_output":' + ($answer | ConvertTo-Json -Depth 10 -Compress) + '}'
exit 0
