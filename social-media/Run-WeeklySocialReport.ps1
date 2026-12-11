#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$NodePath,
    [switch]$Preview
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'WeeklyContent.ps1')
$reportFolder = Join-Path $PSScriptRoot 'reports'
New-Item -ItemType Directory -Path $reportFolder -Force | Out-Null
$today = [TimeZoneInfo]::ConvertTimeBySystemTimeZoneId(
    [DateTimeOffset]::UtcNow, 'Belarus Standard Time').Date
$cycle = $today.AddDays(-(([int]$today.DayOfWeek + 5) % 7))
$day = $cycle.ToString('yyyy-MM-dd')
$previousCycle = $cycle.AddDays(-7)
$previousDay = $previousCycle.ToString('yyyy-MM-dd')
$receipt = Join-Path $reportFolder "$day.social-chat-sent"
$planReceipt = Join-Path $reportFolder "$day.content-chat-sent"
$planPath = Join-Path $reportFolder "$day.content-plan.json"
$report = Join-Path $reportFolder "weekly-$day-$PID.json"
$evidencePath = "$report.evidence"
$log = Join-Path $reportFolder "weekly-$day.log"
if ($Preview) { $log = "$report.preview.log" }
$lock = [System.IO.File]::Open(
    (Join-Path $reportFolder 'weekly-social.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
$previousReportPath = $env:ELPIXEL_REPORT_PATH
$previousPowerShellPath = $env:ELPIXEL_PWSH_PATH
$previousEvidencePath = $env:ELPIXEL_PUBLICATION_EVIDENCE
$sender = Join-Path $PSScriptRoot 'Send-SocialReportToGoogleChat.ps1'
try {
    $reportSent = !$Preview -and (Test-Path -LiteralPath $receipt -PathType Leaf)
    if ($reportSent -and (Test-Path -LiteralPath $planReceipt -PathType Leaf)) {
        Write-Output 'Обе карточки за этот цикл уже отправлены.'
        return
    }
    $env:ELPIXEL_REPORT_PATH = $report
    $env:ELPIXEL_PWSH_PATH = Join-Path $PSHOME 'pwsh.exe'
    $env:ELPIXEL_PUBLICATION_EVIDENCE = $evidencePath
    & $NodePath (Join-Path $PSScriptRoot 'collect.mjs') 5 *> $log
    $collectorExit = $LASTEXITCODE
    if ($collectorExit -notin @(0, 2) -or !(Test-Path -LiteralPath $report -PathType Leaf)) {
        throw "Сборщик не сформировал отчёт. Код $collectorExit. Журнал: $log"
    }
    $evidence = Get-Content -LiteralPath $evidencePath -Raw | ConvertFrom-Json
    $previousPlan = $null
    if (Test-Path -LiteralPath (Join-Path $reportFolder "$previousDay.content-chat-sent")) {
        $previousPlan = Get-Content -LiteralPath (Join-Path $reportFolder "$previousDay.content-plan.json") -Raw | ConvertFrom-Json
    }
    $summary = Get-PublicationSummary $previousPlan $evidence $previousCycle $cycle
    if ($Preview) {
        & $sender -ReportPath $report -Summary $summary -Preview
    } elseif (!$reportSent) {
        $result = & $sender -ReportPath $report -Summary $summary -RequestId (Get-WeeklyRequestId "$day-report")
        Set-Content -LiteralPath $receipt -Value $result -Encoding ascii
        $result
    }

    $kind = if ($previousPlan.kind -eq 'Развлекательная') { 'Экспертная' } else { 'Развлекательная' }
    if (Test-Path -LiteralPath $planPath) {
        $plan = Get-Content -LiteralPath $planPath -Raw | ConvertFrom-Json
    } else {
        $destination = if ($Preview) { "$report.preview-plan" } else { $planPath }
        $sources = $evidence.source
        if ($kind -eq 'Развлекательная') {
            $sources = @($sources -match '^(Instagram|Facebook|Telegram|LinkedIn —)')
        }
        $plan = Get-WeeklyContentPlan $destination $cycle $kind $sources $previousPlan.title
    }
    $card = New-WeeklyContentCard $plan $cycle
    if ($Preview) {
        & $sender -Card $card -Preview
        return
    }
    $reportSentAt = (Get-Item -LiteralPath $receipt).LastWriteTimeUtc
    $wait = [math]::Ceiling(($reportSentAt.AddSeconds(150) - [datetime]::UtcNow).TotalSeconds)
    if ($wait -gt 0) { Start-Sleep -Seconds $wait }
    $result = & $sender -Card $card -RequestId (Get-WeeklyRequestId "$day-plan")
    Set-Content -LiteralPath $planReceipt -Value $result -Encoding ascii
    $result
} finally {
    $env:ELPIXEL_REPORT_PATH = $previousReportPath
    $env:ELPIXEL_PWSH_PATH = $previousPowerShellPath
    $env:ELPIXEL_PUBLICATION_EVIDENCE = $previousEvidencePath
    $lock.Dispose()
}
