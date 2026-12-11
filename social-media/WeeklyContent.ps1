function Get-WeeklyContentPlan($Path, [datetime]$Cycle, $Kind, [string[]]$Sources, $PreviousTitle) {
    $prompt = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'WeeklyContentPrompt.txt') -Raw
    $prompt += [Environment]::NewLine + "Дата задания: $($Cycle.ToString('yyyy-MM-dd')). Выпуск: $($Cycle.AddDays(6).ToString('yyyy-MM-dd')). Жанр: $Kind. Допустимые площадки: $($Sources -join ' | '). Предыдущая тема: $PreviousTitle."
    $output = "$Path.generated"
    $codex = (Get-Command codex.exe -CommandType Application -ErrorAction SilentlyContinue).Source
    if (!$codex) {
        $codex = Get-ChildItem -Path (Join-Path $env:LOCALAPPDATA 'OpenAI/Codex/bin/*/codex.exe') -File |
            Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1 -ExpandProperty FullName
    }
    if (!$codex) { throw 'Codex CLI недоступен для текущего пользователя Windows.' }
    $prompt | & $codex exec --ephemeral --ignore-user-config -s read-only -c 'web_search="live"' -o $output - 1>$null 2>"$Path.log"
    if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $output)) {
        throw "Не удалось подготовить задание. Журнал: $Path.log"
    }
    $plan = Get-Content -LiteralPath $output -Raw | ConvertFrom-Json
    foreach ($field in @('title', 'format', 'trend', 'reference', 'brief')) {
        if ($plan.$field -isnot [string] -or !$plan.$field.Trim() -or $plan.$field.Length -gt 500) {
            throw "Некорректное поле задания: $field"
        }
    }
    foreach ($field in @('trendUrl', 'referenceUrl')) {
        $uri = $null
        if (![uri]::TryCreate($plan.$field, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -ne 'https' -or $uri.UserInfo) {
            throw "Некорректная ссылка в задании: $field"
        }
    }
    if ($Kind -eq 'Экспертная') {
        $sites = @('Сайт RU', 'Сайт EN', 'Сайт PL')
        if ($plan.targets.Count -notin (3..4) -or ($plan.targets.source[0..2] -join '|') -cne ($sites -join '|')) {
            throw 'В задании на статью укажите Сайт RU, Сайт EN и Сайт PL, затем при необходимости площадку для анонса.'
        }
    } elseif ($plan.targets.Count -notin (1..3)) {
        throw 'Для развлекательной публикации нужно указать от одной до трёх площадок.'
    }
    $seen = @()
    foreach ($target in $plan.targets) {
        if ($target.source -cnotin $Sources -or $target.source -in $seen -or
            $target.opening -isnot [string] -or (ConvertTo-PublicationText $target.opening).Split(' ').Count -notin (3..10) -or
            $target.opening.Length -gt 150) {
            throw 'В задании указана неизвестная площадка или некорректное начало публикации.'
        }
        $seen += $target.source
    }
    $plan | Add-Member -NotePropertyName kind -NotePropertyValue $Kind -Force
    $plan | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $output -Encoding utf8
    Move-Item -LiteralPath $output -Destination $Path -Force
    $plan
}

function ConvertTo-PublicationText([string]$Text) {
    ($Text.ToLowerInvariant() -replace 'ё', 'е' -replace '[^\p{L}\p{N}]+', ' ').Trim()
}

function Get-PublicationSummary($Plan, $Evidence, [datetime]$PreviousCycle, [datetime]$Cycle) {
    if (!$Plan) { return 'В прошлом цикле подтверждённого задания в Google Chat не было.' }
    $confirmed = @()
    $pending = @()
    foreach ($target in $Plan.targets) {
        $channel = $Evidence | Where-Object source -CEQ $target.source
        $opening = (ConvertTo-PublicationText $target.opening) + ' '
        $matches = @($channel.posts | Where-Object {
            $_.date -ge $PreviousCycle.ToString('yyyy-MM-dd') -and $_.date -le $Cycle.ToString('yyyy-MM-dd') -and
                (((ConvertTo-PublicationText $_.title) + ' ').StartsWith($opening, [StringComparison]::Ordinal) -or
                 ((ConvertTo-PublicationText $_.text) + ' ').StartsWith($opening, [StringComparison]::Ordinal))
        })
        if ($matches.Count) { $confirmed += $target.source }
        else { $pending += $target.source }
    }
    $summary = if ($confirmed.Count) { "«$($Plan.title)»: публикация подтверждена — $($confirmed -join ', ')." }
        else { "Публикацию «$($Plan.title)» пока не удалось подтвердить." }
    if ($pending.Count) { $summary += " Требуется проверка: $($pending -join ', ')." }
    $summary
}

function New-WeeklyContentCard($Plan, [datetime]$Cycle) {
    $encode = { param($value) [System.Net.WebUtility]::HtmlEncode([string]$value) }
    $channels = for ($index = 0; $index -lt $Plan.targets.Count; $index++) {
        $target = $Plan.targets[$index]
        $label = if ($Plan.kind -eq 'Экспертная' -and $index -eq 3) { '<b>Анонс:</b> ' }
            elseif ($Plan.kind -ne 'Экспертная' -and $index -eq 0) { '<b>Основная:</b> ' }
            else { '' }
        "$label$( & $encode $target.source ) — «$( & $encode $target.opening )»"
    }
    $trend = '<b>Тренд</b><br>{0} <a href="{1}">Источник</a>' -f (& $encode $Plan.trend), (& $encode $Plan.trendUrl)
    $reference = '<b>Что подсмотрели у других</b><br>{0} <a href="{1}">Пример</a>' -f (& $encode $Plan.reference), (& $encode $Plan.referenceUrl)
    $distribution = if ($Plan.kind -eq 'Экспертная') {
        '<b>Выход статьи на трёх сайтах — RU, EN, PL</b><br>Начало заголовка или подписи'
    } else { '<b>Площадки и начало заголовка или подписи</b>' }
    $widgets = @(
        @{ textParagraph = @{ text = $trend } }
        @{ textParagraph = @{ text = "<b>Одна публикация · $( & $encode $Plan.format )</b><br>$( & $encode $Plan.title )<br>$( & $encode $Plan.brief )" } }
        @{ textParagraph = @{ text = $reference } }
        @{ textParagraph = @{ text = "$distribution<br>$($channels -join '<br>')" } }
    )
    if ($Plan.kind -eq 'Экспертная') {
        $widgets += @{
            textParagraph = @{
                text = '<b>Опыт El Pixel и авторство</b><br>Перед написанием найдите похожие проекты El Pixel, изучите кейсы и поговорите с коллегами, которые работали над ними. Стройте статью в первую очередь на подтверждённом опыте компании: какую задачу решали, что сделали и как проверили результат. Если такой опыт есть, по возможности укажите автором сотрудника, который участвовал в работе и подготовил статью или внёс существенный вклад в её написание.'
            }
        }
    }
    @{
        cardId = 'el-pixel-content-plan'
        card = @{
            header = @{
                title = 'Тема недели El Pixel'
                subtitle = "Выпустить в понедельник, $($Cycle.AddDays(6).ToString('dd MMMM', [cultureinfo]'ru-RU'))"
            }
            sections = @(@{ widgets = $widgets })
        }
    }
}

function Get-WeeklyRequestId([string]$Key) {
    $bytes = [System.Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("ElPixel:$Key"))
    [guid]::new([byte[]]$bytes[0..15])
}
