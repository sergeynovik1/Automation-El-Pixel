param(
    [switch]$ArchiveOnly,
    # Calendar preview for a Minsk date. Does not collect or publish a report.
    [datetime]$PreviewDate
)

function Test-BelarusWorkingDay {
    param([datetime]$Date)

    # El Pixel follows a Monday-Friday schedule without workday transfers.
    if ($Date.DayOfWeek -in @('Saturday', 'Sunday')) { return $false }

    # Non-working holidays under Presidential Decree No. 157.
    $fixedHolidays = @('01-01', '01-02', '01-07', '03-08', '05-01', '05-09', '07-03', '11-07', '12-25')
    if ($Date.ToString('MM-dd', [cultureinfo]::InvariantCulture) -in $fixedHolidays) { return $false }

    # Julian computus for Orthodox Easter. Radunitsa falls nine days later.
    $year = $Date.Year
    $paschalOffset = (19 * ($year % 19) + 15) % 30
    $sundayOffset = (2 * ($year % 4) + 4 * ($year % 7) - $paschalOffset + 34) % 7
    $julian = [System.Globalization.JulianCalendar]::new()
    $radunitsa = $julian.ToDateTime($year, 3, 22, 0, 0, 0, 0).AddDays($paschalOffset + $sundayOffset + 9)
    if ($Date.Date -eq $radunitsa) { return $false }

    return $true
}

function Get-ReminderRows {
    param([object[]]$Rows)
    foreach ($row in $Rows) {
        $count = 0
        if ([int]::TryParse($row.'Непрочитанные во входящих', [ref]$count) -and $count -ge 20) {
            $row
        }
    }
}

function Get-PreviousUnreadCounts {
    param([string]$Archive, [string]$Day)

    $previousReport = Get-ChildItem -LiteralPath $Archive -Filter '*.csv' -File |
        Where-Object { $_.BaseName -match '^\d{4}-\d{2}-\d{2}$' -and $_.BaseName -lt $Day } |
        Sort-Object Name -Descending |
        Select-Object -First 1

    $counts = @{}
    if ($previousReport) {
        foreach ($row in (Import-Csv -LiteralPath $previousReport.FullName -Delimiter ';' -Encoding utf8)) {
            $count = 0
            if ($row.Email -and [int]::TryParse($row.'Непрочитанные во входящих', [ref]$count)) {
                $counts[$row.Email] = $count
            }
        }
    }
    return $counts
}

function New-ReminderJson {
    param([string[]]$UserIds, [object[]]$Rows, [hashtable]$PreviousCounts)
    if (!$UserIds.Count -or $UserIds.Count -ne $Rows.Count -or @($UserIds | Where-Object { $_ -notmatch '^\d+$' }).Count) {
        throw 'Invalid Google Chat user IDs.'
    }
    $mentions = @(for ($index = 0; $index -lt $Rows.Count; $index++) {
        $row = $Rows[$index]
        $count = [int]$row.'Непрочитанные во входящих'
        $trend = ''
        if ($PreviousCounts.ContainsKey($row.Email)) {
            $previousCount = $PreviousCounts[$row.Email]
            $trend = if ($count -gt $previousCount) { ' 📈' }
                elseif ($count -lt $previousCount) { ' 📉' }
                else { ' ➖' }
        }
        "<users/$($UserIds[$index])> — *$count*$trend"
    })
    @{ text = "Пожалуйста, обратите внимание на свою почту. У вас 20 или более непрочитанных писем во входящих Gmail.`n`n$($mentions -join "`n")" } | ConvertTo-Json -Compress
}

$ErrorActionPreference = 'Stop'
$minsk = [TimeZoneInfo]::FindSystemTimeZoneById('Belarus Standard Time')
$now = [TimeZoneInfo]::ConvertTimeFromUtc([DateTime]::UtcNow, $minsk)
if ($PSBoundParameters.ContainsKey('PreviewDate')) {
    [pscustomobject]@{
        Date = $PreviewDate.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
        WorkingDay = Test-BelarusWorkingDay -Date $PreviewDate
    }
    return
}

$day = $now.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
if (!(Test-BelarusWorkingDay -Date $now)) {
    Write-Output "Skipped $day (Minsk): non-working day in Belarus."
    return
}

$state = Join-Path $env:LOCALAPPDATA 'ElPixel\WorkspaceUnreadReport'
$archive = Join-Path $state 'reports'
$python = Join-Path $env:USERPROFILE '.cache\codex-runtimes\codex-primary-runtime\dependencies\python\python.exe'
$env:PYTHONPATH = Join-Path $state 'python-packages'
$report = Join-Path $archive "$day.csv"
$pending = Join-Path $archive "$day-$PID.pending.csv"
$webhookFile = Join-Path $state 'chat-webhook.dpapi'
$sentFile = Join-Path $archive "$day.chat-sent"
$log = Join-Path $archive "$day.log"

New-Item -ItemType Directory -Path $archive -Force | Out-Null
$lock = [System.IO.File]::Open((Join-Path $archive 'run.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
try {
    if ((Test-Path -LiteralPath $sentFile) -and (Test-Path -LiteralPath $report)) {
        Write-Output "Report already published for $day."
        return
    }

    if (!(Test-Path -LiteralPath $report)) {
        & $python -B (Join-Path $PSScriptRoot 'workspace_unread.py') `
            --credentials (Join-Path $state 'service-account.json') `
            --admin 'sergey.novik@el-pixel.com' --output $pending *> $log
        $result = $LASTEXITCODE
        if ($result -notin @(0, 2) -or !(Test-Path -LiteralPath $pending)) {
            throw "Report generation failed (exit $result). See $log."
        }
        Move-Item -LiteralPath $pending -Destination $report
    }

    $rows = @(Import-Csv -LiteralPath $report -Delimiter ';' -Encoding utf8)
    $missing = @($rows | Where-Object { [string]::IsNullOrWhiteSpace($_.'Непрочитанные во входящих') }).Count

    if (!$ArchiveOnly) {
        $reminderRows = @(Get-ReminderRows -Rows $rows)
        if (!$reminderRows.Count) {
            Write-Output "No Chat reminder needed for $day."
            return
        }
        $emails = @($reminderRows | ForEach-Object { $_.Email })
        $idsJson = & $python -B (Join-Path $PSScriptRoot 'workspace_unread.py') `
            --credentials (Join-Path $state 'service-account.json') `
            --admin 'sergey.novik@el-pixel.com' --chat-users $emails
        if ($LASTEXITCODE -ne 0) { throw 'Google Chat user ID lookup failed. The CSV is archived.' }
        $userIds = @($idsJson | ConvertFrom-Json)
        if ($userIds.Count -ne $reminderRows.Count) { throw 'Google Chat user ID lookup returned an unexpected count.' }
        $previousCounts = Get-PreviousUnreadCounts -Archive $archive -Day $day
        $body = New-ReminderJson -UserIds $userIds -Rows $reminderRows -PreviousCounts $previousCounts
        if (!(Test-Path -LiteralPath $webhookFile)) {
            throw 'Google Chat webhook configuration is missing. The CSV is archived.'
        }
        $secret = Get-Content -LiteralPath $webhookFile | ConvertTo-SecureString
        $url = [System.Net.NetworkCredential]::new('', $secret).Password
        if ($url -cnotmatch '^https://chat\.googleapis\.com/v1/spaces/AAAASFTYXEA/messages\?key=[\w-]+&token=[\w-]+$') {
            throw 'The Google Chat webhook does not match the administrative space.'
        }
        try {
            $message = Invoke-RestMethod -Uri $url -Method Post -ContentType 'application/json; charset=utf-8' `
                -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 30
        }
        catch {
            $status = $_.Exception.Response.StatusCode
            throw "Google Chat delivery failed. HTTP status: $status. The CSV is archived."
        }
        if ($message.name -notlike 'spaces/AAAASFTYXEA/messages/*') {
            throw 'Google Chat did not acknowledge a message in the administrative space.'
        }
        Set-Content -LiteralPath $sentFile -Value $message.name -Encoding ascii
        Write-Output "Google Chat acknowledged delivery for $day."
    }

    Write-Output "Archived $($rows.Count) accounts ($missing without counts) in $report."
}
finally {
    Remove-Item -LiteralPath $pending -ErrorAction SilentlyContinue
    $lock.Dispose()
}
