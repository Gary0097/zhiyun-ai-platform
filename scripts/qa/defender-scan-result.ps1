# Return a publishable result only after every evidence source succeeded.
function Get-DefenderScanResult([System.Collections.IDictionary]$Report) {
    if ($Report.detections.Count -gt 0 -or $Report.detectionEvents.Count -gt 0) {
        return 'detected'
    }
    if ($Report.expectedSha256 -and $Report.postScanSha256 -cne $Report.expectedSha256) {
        return 'changed-or-missing'
    }
    if ($Report.errors.Count -gt 0 -or $Report.scanExitCode -ne 0 -or
        $Report.exclusionCheckExitCode -ne 1 -or -not $Report.sha256 -or
        $Report.sha256 -cne $Report.expectedSha256) {
        return 'incomplete'
    }
    return 'clean'
}
