#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory, ParameterSetName = 'Report')]
    [string]$ReportPath,
    [Parameter(Mandatory, ParameterSetName = 'Card')]
    [hashtable]$Card,
    [string]$Summary,
    [switch]$Preview,
    [switch]$CheckWebhook,
    [switch]$Configure
)

$ErrorActionPreference = 'Stop'
$spaceId = 'AAAAh7WXc1w'
if ($PSCmdlet.ParameterSetName -eq 'Report') {
$rows = @(Get-Content -LiteralPath $ReportPath -Raw | ConvertFrom-Json)
if (!$rows.Count -or @($rows | Where-Object { !$_.title -or (!$_.dates.Count -and !$_.sources.Count) }).Count) {
    throw 'Укажите краткий отчёт о последних публикациях.'
}

$widgets = @(foreach ($row in $rows) {
    $title = [System.Net.WebUtility]::HtmlEncode($row.title)
    $entries = if ($row.dates.Count) { $row.dates } else { $row }
    $lines = foreach ($entry in $entries) {
        $day = if ($entry.date) { $entry.date } else { $entry.sharedOn }
        $date = if ($day) {
            [datetime]::ParseExact($day, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture).ToString('dd MMMM yyyy', [cultureinfo]'ru-RU')
        } else { 'Дата неизвестна' }
        if (!$entry.date -and $entry.sharedOn) { $date = "Пост от $date" }
        $sources = [System.Net.WebUtility]::HtmlEncode($entry.sources -join ', ')
        "$date · $sources"
    }
    @{ decoratedText = @{ text = "<b>$title</b><br>$($lines -join '<br>')"; wrapText = $true } }
})
$sections = @(@{ widgets = $widgets })
if ($Summary) {
    $sections += @{ header = 'Проверка задания прошлой недели'; widgets = @(
        @{ textParagraph = @{ text = [System.Net.WebUtility]::HtmlEncode($Summary) } }
    ) }
}
$Card = @{
        cardId = 'el-pixel-social-publications'
        card = @{
            header = @{ title = 'Последние публикации El Pixel' }
            sections = $sections
        }
}
}
$body = @{ cardsV2 = @($Card) } | ConvertTo-Json -Depth 12 -Compress

if ($CheckWebhook -and $Configure) {
    throw 'Проверка вебхука несовместима с настройкой.'
}
if ($Preview -and !$CheckWebhook) {
    $body
    return
}

$folders = @($env:LOCALAPPDATA, [Environment]::GetFolderPath('LocalApplicationData')) |
    Where-Object { $_ -and [IO.Path]::IsPathFullyQualified($_) } | Select-Object -Unique
$paths = @(foreach ($folder in $folders) {
    Join-Path $folder 'ElPixel\social-chat-webhook.dpapi'
})
$credential = Join-Path $PSScriptRoot '.secrets\social-chat-webhook.dpapi'
$paths = @($credential) + $paths
if ($Configure) {
    $secret = Read-Host 'Вставьте URL вебхука группы El Pixel - Social & Marketing' -AsSecureString
} else {
    $failures = @()
    foreach ($path in $paths) {
        try {
            $encrypted = [IO.File]::ReadAllText($path)
            break
        } catch {
            $failures += "$path ($($_.Exception.GetBaseException().GetType().Name))"
        }
    }
    if ($failures.Count -eq $paths.Count) {
        throw "Ошибка чтения вебхука Google Chat для $([Environment]::UserName): $($failures -join ', ')"
    }
    try {
        $secret = ConvertTo-SecureString -String $encrypted -ErrorAction Stop
    } catch {
        throw "Ошибка расшифровки вебхука Google Chat для $([Environment]::UserName): $path"
    }
}
$url = [System.Net.NetworkCredential]::new('', $secret).Password
if ($url -cnotmatch "^https://chat\.googleapis\.com/v1/spaces/$spaceId/messages\?key=[\w-]+&token=[\w-]+$") {
    throw 'Вебхук не соответствует группе El Pixel - Social & Marketing.'
}
if ($CheckWebhook) {
    Write-Output "Вебхук доступен и соответствует группе. Файл: $path"
    return
}
for ($attempt = 1; $attempt -le 3; $attempt++) {
    try {
        $message = Invoke-RestMethod -Uri $url -Method Post -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 30 -MaximumRedirection 0
        break
    } catch {
        $status = [int]$_.Exception.Response.StatusCode
        $errorType = $_.Exception.GetType().Name
        if ($attempt -lt 3 -and $status -in @(429, 500, 502, 503, 504)) {
            Write-Warning "Google Chat: HTTP $status, попытка $attempt из 3. Повтор через $($attempt * 15) с."
            Start-Sleep -Seconds ($attempt * 15)
            continue
        }
        throw "Google Chat не подтвердил отправку. HTTP: $status; тип ошибки: $errorType; попытка: $attempt."
    }
}
if ($message.name -cnotlike "spaces/$spaceId/messages/*") {
    throw 'Google Chat не подтвердил доставку в целевую группу.'
}
if ($Configure) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $credential) -Force | Out-Null
    $secret | ConvertFrom-SecureString | Set-Content -LiteralPath $credential -NoNewline
}
$message.name
