#requires -Version 7.0
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$credentialPath = Join-Path $env:LOCALAPPDATA 'ElPixel\linkedin-member-token.txt'
if (-not (Test-Path -LiteralPath $credentialPath -PathType Leaf)) {
    throw 'Сохранённый токен личного LinkedIn отсутствует.'
}

$token = Get-Content -LiteralPath $credentialPath -Raw | ConvertTo-SecureString
$endpoint = 'https://api.linkedin.com/rest/memberSnapshotData'
$headers = @{ 'LinkedIn-Version' = '202312'; 'X-Restli-Protocol-Version' = '2.0.0' }
$request = @{
    Authentication = 'Bearer'
    Token = $token
    Headers = $headers
    MaximumRedirection = 0
    TimeoutSec = 20
    SkipHttpErrorCheck = $true
    StatusCodeVariable = 'status'
}
$domains = @{
    MEMBER_SHARE_INFO = 'post'
    INSTANT_REPOSTS = 'repost'
    ARTICLES = 'article'
}

foreach ($domain in $domains.Keys) {
    $uri = [uri]"${endpoint}?q=criteria&domain=$domain&count=100"
    $visited = [System.Collections.Generic.HashSet[string]]::new()
    while ($uri) {
        if (-not $visited.Add($uri.AbsoluteUri)) {
            throw "LinkedIn повторил страницу результатов для $domain."
        }
        $response = Invoke-RestMethod -Uri $uri @request
        if ($status -eq 404 -and $response.message -like 'No data found*') {
            break
        }
        if ($status -ne 200) {
            throw "LinkedIn Member Snapshot API вернул HTTP $status для $domain."
        }
        foreach ($row in $response.elements.snapshotData) {
            $link = $row.ShareLink ?? $row.Link ?? $row.Url ?? $row.'Article URL'
            $date = $row.Date ?? $row.'Published Date' ?? $row.PublishedAt
            $parsed = [DateTimeOffset]::MinValue
            $hasDate = [DateTimeOffset]::TryParse(
                $date, [cultureinfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)
            if ($link -match '^https://(?:[a-z]+\.)?linkedin\.com/' -and $hasDate) {
                [pscustomobject]@{
                    url = $link
                    title = $row.Title ?? ''
                    text = $row.ShareCommentary ?? $row.Text ?? $row.Content ?? ''
                    publishedAt = $parsed.ToUniversalTime().ToString('o')
                    type = $domains[$domain]
                    visibility = $row.Visibility
                }
            }
        }
        $next = $response.paging.links | Where-Object rel -EQ 'next' | Select-Object -First 1
        if (-not $next.href) {
            break
        }
        $uri = [uri]::new($uri, $next.href)
        if ($uri.GetLeftPart([System.UriPartial]::Path) -cne $endpoint) {
            throw 'LinkedIn вернул неожиданный адрес следующей страницы.'
        }
    }
}
