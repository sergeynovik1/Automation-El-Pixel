#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$NodePath,
    [switch]$Preview
)

$ErrorActionPreference = 'Stop'
$reportFolder = Join-Path $PSScriptRoot 'reports'
New-Item -ItemType Directory -Path $reportFolder -Force | Out-Null
$day = [TimeZoneInfo]::ConvertTimeBySystemTimeZoneId(
    [DateTimeOffset]::UtcNow, 'Belarus Standard Time').ToString('yyyy-MM-dd')
$receipt = Join-Path $reportFolder "$day.social-chat-sent"
$report = Join-Path $reportFolder "weekly-$day-$PID.json"
$log = Join-Path $reportFolder "weekly-$day.log"
$lock = [System.IO.File]::Open(
    (Join-Path $reportFolder 'weekly-social.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
$previousReportPath = $env:ELPIXEL_REPORT_PATH
$previousPowerShellPath = $env:ELPIXEL_PWSH_PATH
try {
    if (!$Preview -and (Test-Path -LiteralPath $receipt -PathType Leaf)) {
        Write-Output 'Карточка за эту дату уже отправлена.'
        return
    }
    $env:ELPIXEL_REPORT_PATH = $report
    $env:ELPIXEL_PWSH_PATH = Join-Path $PSHOME 'pwsh.exe'
    & $NodePath (Join-Path $PSScriptRoot 'collect.mjs') 1 *> $log
    $collectorExit = $LASTEXITCODE
    if ($collectorExit -notin @(0, 2) -or !(Test-Path -LiteralPath $report -PathType Leaf)) {
        throw "Сборщик не сформировал отчёт. Код $collectorExit. Журнал: $log"
    }
    $result = & (Join-Path $PSScriptRoot 'Send-SocialReportToGoogleChat.ps1') -ReportPath $report -Preview:$Preview
    if (!$Preview) {
        Set-Content -LiteralPath $receipt -Value $result -Encoding ascii
    }
    $result
} finally {
    $env:ELPIXEL_REPORT_PATH = $previousReportPath
    $env:ELPIXEL_PWSH_PATH = $previousPowerShellPath
    $lock.Dispose()
}
