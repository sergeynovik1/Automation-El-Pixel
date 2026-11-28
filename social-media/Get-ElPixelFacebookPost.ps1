#requires -Version 7.0
[CmdletBinding()]
param(
    [switch]$Configure,
    [switch]$ConfigureSystemUser,
    [ValidateRange(1, 100)]
    [int]$Count = 1
)

$ErrorActionPreference = 'Stop'
$pageId = '105696125351316'
$apiVersion = 'v27.0'
$credentialPath = Join-Path $env:LOCALAPPDATA 'ElPixel\facebook-page-token.txt'

if ($Configure -and $ConfigureSystemUser) {
    throw 'Выберите только один способ настройки.'
}

if ($ConfigureSystemUser) {
    $systemToken = Read-Host 'Вставьте новый токен системного пользователя Meta' -AsSecureString
    $accountUri = 'https://graph.facebook.com/{0}/me/accounts?fields=id,access_token&limit=100' -f $apiVersion
    $accounts = Invoke-RestMethod -Uri $accountUri -Authentication Bearer -Token $systemToken `
        -TimeoutSec 30 -MaximumRedirection 0 -SkipHttpErrorCheck -StatusCodeVariable accountStatus
    if ($accountStatus -ne 200) {
        throw "Meta не выдала токен страницы (HTTP $accountStatus, код Meta $($accounts.error.code))."
    }
    $page = $accounts.data | Where-Object id -EQ $pageId | Select-Object -First 1
    if (-not $page.access_token) {
        throw 'El Pixel отсутствует в списке страниц системного пользователя. Проверьте назначение страницы и разрешения токена.'
    }
    $token = ConvertTo-SecureString $page.access_token -AsPlainText -Force
} elseif ($Configure) {
    $token = Read-Host 'Вставьте Page Access Token для El Pixel' -AsSecureString
} elseif ($env:META_PAGE_ACCESS_TOKEN) {
    $token = ConvertTo-SecureString $env:META_PAGE_ACCESS_TOKEN -AsPlainText -Force
} elseif (Test-Path -LiteralPath $credentialPath -PathType Leaf) {
    $token = Get-Content -LiteralPath $credentialPath -Raw | ConvertTo-SecureString
} else {
    throw 'Токен страницы отсутствует. Запустите скрипт с параметром -ConfigureSystemUser или -Configure.'
}

$results = [System.Collections.Generic.List[object]]::new()
$endpoint = "https://graph.facebook.com/$apiVersion/$pageId/published_posts"
$fields = 'id,created_time,message,permalink_url'
$cursor = $null
# Meta can rank the results. Compare dates across the results it exposes.
do {
    $uri = "${endpoint}?fields=$fields&limit=100"
    if ($cursor) {
        $uri += '&after=' + [uri]::EscapeDataString($cursor)
    }
    $response = Invoke-RestMethod -Uri $uri -Authentication Bearer -Token $token `
        -TimeoutSec 30 -MaximumRedirection 0 -SkipHttpErrorCheck -StatusCodeVariable status
    if ($status -ne 200) {
        $code = $response.error.code
        throw "Meta Graph API отклонил запрос (HTTP $status, код Meta $code). Проверьте токен и права для страницы El Pixel."
    }
    foreach ($post in $response.data) {
        $results.Add($post)
    }
    $nextCursor = $null
    if ($response.paging.next) {
        $nextCursor = $response.paging.cursors.after
        if (-not $nextCursor -or $nextCursor -eq $cursor) {
            throw 'Meta вернула ссылку на следующую страницу без нового курсора.'
        }
    }
    $cursor = $nextCursor
} while ($cursor)

if ($Configure -or $ConfigureSystemUser) {
    # On Windows, DPAPI ties the encrypted token to this Windows user and computer.
    $folder = Split-Path -Parent $credentialPath
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $token | ConvertFrom-SecureString | Set-Content -LiteralPath $credentialPath -NoNewline
}

$latest = $results | Sort-Object { [DateTimeOffset]$_.created_time } -Descending | Select-Object -First $Count
if (-not $latest) {
    Write-Output 'Meta Graph API не вернул опубликованных записей.'
    return
}

foreach ($post in $latest) {
    [pscustomobject]@{
        Platform = 'Facebook El Pixel'
        PublishedAt = ([DateTimeOffset]$post.created_time).ToOffset([TimeSpan]::FromHours(3)).ToString('yyyy-MM-dd HH:mm:ss zzz')
        Text = $post.message
        Url = $post.permalink_url
    }
}
