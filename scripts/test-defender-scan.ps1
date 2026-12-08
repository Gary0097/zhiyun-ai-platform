$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'qa/defender-scan-result.ps1')
$hash = 'a' * 64
$complete = @{
    errors=@(); detections=@(); detectionEvents=@(); scanExitCode=0; exclusionCheckExitCode=1
    expectedSha256=$hash; sha256=$hash; postScanSha256=$hash
}
$tests = @(
    @{changes=@{}; want='clean'}
    @{changes=@{detections=@(@{actionSuccess=$true})}; want='detected'}
    @{changes=@{detectionEvents=@(@{eventId=1117}); postScanSha256=$null}; want='detected'}
    @{changes=@{postScanSha256=$null}; want='changed-or-missing'}
    @{changes=@{postScanSha256='b' * 64}; want='changed-or-missing'}
    @{changes=@{sha256='b' * 64}; want='incomplete'}
    @{changes=@{scanExitCode=2}; want='incomplete'}
    @{changes=@{scanExitCode=$null}; want='incomplete'}
    @{changes=@{exclusionCheckExitCode=0}; want='incomplete'}
    @{changes=@{errors=@('Operational log unavailable')}; want='incomplete'}
)
foreach ($test in $tests) {
    $report = $complete.Clone()
    foreach ($key in $test.changes.Keys) { $report[$key] = $test.changes[$key] }
    $result = Get-DefenderScanResult $report
    if ($result -ne $test.want) { throw "Expected $($test.want), got $result for $($test.changes | ConvertTo-Json)." }
}
Write-Output "PASS $($tests.Count) Defender qualification cases."
