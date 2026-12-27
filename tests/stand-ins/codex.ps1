# Stands in for Codex during tests. The test writes down beforehand what the next
# implementer or reviewer does. No model is called.
$ErrorActionPreference = 'Stop'
$state = $env:BUILDER_TEST_STATE
$words = @($args | ForEach-Object { [string]$_ })
# The value that follows an option, such as --model.
function Option([string] $Name) { $at = [array]::IndexOf($words, $Name); if ($at -ge 0) { $words[$at + 1] } }
if ($words -contains '--version') { 'codex stand-in'; exit 0 }
if ($words -contains '--help') { '--ephemeral --model --config --sandbox --cd --output-schema --output-last-message --json'; exit 0 }

$reader = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false))
$prompt = $reader.ReadToEnd()
# Only the reviewer runs read-only, so that tells the two apart.
$role = if ((Option '--sandbox') -eq 'read-only') { 'reviewer' } else { 'implementer' }
$path = Join-Path $state 'codex.json'
# A draft and the card beside it may call at the same moment.
$lock = [System.Threading.Mutex]::new($false, "Local\builder-test-$(Split-Path -Leaf $state)")
try { [void]$lock.WaitOne() } catch [System.Threading.AbandonedMutexException] { }
$plan = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
$plan.calls += @{ role = $role; model = (Option '--model'); prompt = $prompt }
# Take the next step from the list for this role.
$step = @($plan.$role)[0]
$plan.$role = @($plan.$role | Select-Object -Skip 1)
$plan | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path -Encoding utf8
$lock.ReleaseMutex()

if ($null -ne $step -and $step.PSObject.Properties['limit']) {
    '{"type":"error","message":"You''ve hit your usage limit. Please try again at 11:59 PM."}'
    exit 1
}
if ($role -eq 'reviewer') {
    $answer = @{ verdict = 'approved'; summary = 'Fine.'; requirements = @(); findings = @(); humanReviewFocus = @() }
    if ($null -ne $step) {
        $answer.verdict = 'changes_requested'
        $answer.findings = @(@{ id = 'F1'; severity = $step.severity; title = $step.title; file = 'value.txt'; line = 1; explanation = 'Seen by the test.'; suggestedFix = 'Fix it.' })
        if ($step.severity -eq 'low' -or $step.PSObject.Properties['approves']) { $answer.verdict = 'approved' }
    }
} else {
    if ($null -eq $step) { [Console]::Error.WriteLine('The test did not expect another implementer.'); exit 3 }
    foreach ($file in $step.files.PSObject.Properties) {
        $target = Join-Path (Option '--cd') $file.Name
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
        [System.IO.File]::WriteAllText($target, $file.Value)
    }
    if ($step.PSObject.Properties['run']) { Push-Location (Option '--cd'); Invoke-Expression $step.run; Pop-Location }
    $answer = @{ status = 'implemented'; summary = 'Done.'; filesChanged = @(); notes = @() }
}
$answer | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Option '--output-last-message') -Encoding utf8
exit 0
