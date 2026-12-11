import { execFile } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, readFile, rename, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { chromium } from 'playwright';

const args = process.argv.slice(2);
const linkedinOnly = args.includes('--linkedin-only');
const count = Number(args.find(arg => arg !== '--linkedin-only') ?? 5);
if (!Number.isInteger(count) || count < 1 || count > 100) {
  throw new Error('Укажите число публикаций на ресурс от 1 до 100.');
}

const root = fileURLToPath(new URL('.', import.meta.url));
const browser = linkedinOnly ? null : await chromium.launch({ channel: 'chrome', headless: true });
const publicContext = await browser?.newContext();

function record(url, text, publishedAt, title = '') {
  return { url, title: title.trim(), text: text.trim(), publishedAt: publishedAt || null };
}

async function withPage(context, url, read, ready) {
  const page = await context.newPage();
  try {
    await page.goto(url, { waitUntil: 'domcontentloaded', timeout: 25000 });
    if (ready) await page.locator(ready).first().waitFor({ timeout: 8000 }).catch(() => {});
    return await read(page);
  } finally {
    await page.close();
  }
}

function ordered(posts) {
  const unique = new Map(posts.filter(post => post.url).map(post => [post.url, post]));
  for (const post of unique.values()) {
    const time = Date.parse(post.publishedAt);
    post.publishedAt = Number.isFinite(time) ? new Date(time).toISOString() : null;
  }
  return [...unique.values()].sort((a, b) =>
    (Date.parse(b.publishedAt || b.sharedAt) || 0) - (Date.parse(a.publishedAt || a.sharedAt) || 0));
}

async function blog(url) {
  const entries = await withPage(publicContext, url, page => page.locator(
    '.featured-post__title-link, .post-card__title-link'
  ).evaluateAll(links => links.map(link => ({
    title: link.textContent,
    url: link.href,
    publishedAt: link.closest('article')?.querySelector('time')?.dateTime
  }))));
  const posts = [];
  for (const entry of entries.slice(0, count)) {
    const article = await withPage(publicContext, entry.url, page => page.evaluate(() => ({
      text: (document.querySelector('.entry-content, .post-content, article, main') || document.body).innerText,
      publishedAt: document.querySelector('meta[property="article:published_time"]')?.content
        || document.querySelector('article time')?.dateTime
    }))).catch(() => ({ text: '' }));
    posts.push(record(entry.url, article.text, entry.publishedAt || article.publishedAt, entry.title));
  }
  return posts;
}

async function instagram(handle) {
  const url = 'https://www.instagram.com/' + handle + '/embed/';
  const html = await withPage(publicContext, url, page => page.content());
  const normalized = html.replace(/\\+"/g, '"');
  const posts = [];
  const matches = [...normalized.matchAll(/"shortcode_media":\{"__typename":"[^"]+","id":"\d+","shortcode":"([^"]+)"/g)];
  for (const [index, match] of matches.entries()) {
    const block = normalized.slice(match.index, matches[index + 1]?.index ?? normalized.length);
    const timestamp = block.match(/"taken_at_timestamp":(\d+)/)?.[1];
    const caption = block.match(/"edge_media_to_caption":\{"edges":\[\{"node":\{"text":"(.*?)"\}\}\]/s)?.[1] || '';
    if (!timestamp) continue;
    const clean = caption.replace(/\\+u([\da-f]{4})/gi, (_, hex) => String.fromCharCode(parseInt(hex, 16)))
      .replace(/\\+n/g, '\n').replace(/\\+"/g, '"');
    posts.push(record('https://www.instagram.com/p/' + match[1] + '/', clean, new Date(Number(timestamp) * 1000).toISOString()));
  }
  return posts;
}

async function telegram(url) {
  return withPage(publicContext, url, page => page.locator('.tgme_widget_message').evaluateAll(nodes =>
    nodes.map(node => ({
      url: node.querySelector('.tgme_widget_message_date')?.href,
      title: '',
      text: node.querySelector('.tgme_widget_message_text')?.innerText || '',
      publishedAt: node.querySelector('time')?.dateTime || null
    }))));
}

async function rss(url) {
  const response = await publicContext.request.get(url, { timeout: 15000 });
  if (!response.ok()) throw new Error('RSS вернул HTTP ' + response.status());
  const xml = await response.text();
  const page = await publicContext.newPage();
  try {
    return await page.evaluate(xmlText => {
      const document = new DOMParser().parseFromString(xmlText, 'text/xml');
      return [...document.querySelectorAll('item')].map(item => ({
        url: item.querySelector('link')?.textContent.split('?')[0],
        title: item.querySelector('title')?.textContent || '',
        text: new DOMParser().parseFromString(item.getElementsByTagName('content:encoded')[0]?.textContent ||
          item.querySelector('description')?.textContent || '', 'text/html').body.textContent.trim(),
        publishedAt: item.querySelector('pubDate')?.textContent || null
      }));
    }, xml);
  } finally {
    await page.close();
  }
}

async function linkedIn(url, { articles = false, personal = false } = {}) {
  const { posts, challenge } = await withPage(publicContext, url, page => page.evaluate(articleOnly => {
    const cards = [...document.querySelectorAll(
      '.feed-shared-update-v2, .main-feed-activity-card, .activities__list .activity, [data-urn*="urn:li:activity:"]'
    )];
    const posts = cards.map(card => {
      const article = card.querySelector('a[href*="/pulse/"]');
      if (articleOnly && !article) return null;
      const activity = card.getAttribute('data-urn')?.match(/activity:(\d+)/)?.[1];
      const post = card.querySelector('a[href*="/posts/"], a[href*="/feed/update/"]');
      const link = (articleOnly ? article : post || article)?.href;
      const text = card.querySelector('.feed-shared-update-v2__description, .update-components-text, .main-feed-activity-card__commentary, .activity__commentary, .attributed-text-segment-list');
      return {
        url: link?.split('?')[0] || (activity ? 'https://www.linkedin.com/feed/update/urn:li:activity:' + activity + '/' : ''),
        title: article?.innerText?.trim() || '',
        text: text?.innerText?.trim() || '',
        publishedAt: card.querySelector('time')?.dateTime ||
          (activity ? new Date(Number(BigInt(activity) >> 22n)).toISOString() : null)
      };
    }).filter(item => item?.url && (item.text || item.title));
    return { posts, challenge: /just a moment/i.test(document.title) || Boolean(document.querySelector('#challenge-form')) };
  }, articles), '.feed-shared-update-v2, .main-feed-activity-card, [data-urn*="activity"], #challenge-form');
  if (!posts.length && challenge) throw new Error('LinkedIn показал экран проверки браузера.');
  if (personal && !posts.length) throw new Error('LinkedIn не показывает активность профиля гостям.');
  if (!posts.length) throw new Error('LinkedIn не показал публикации в фоновой сессии.');
  if (articles) {
    for (const item of posts.slice(0, count)) {
      const detail = await withPage(publicContext, item.url, page => page.evaluate(() => ({
        title: document.querySelector('h1')?.innerText,
        text: document.querySelector('.article-main__content, .article-content, article')?.innerText,
        publishedAt: document.querySelector('time')?.dateTime
      }))).catch(() => ({}));
      item.title = detail.title || item.title;
      item.text = detail.text || item.text;
      item.publishedAt = detail.publishedAt || item.publishedAt;
    }
  }
  return posts;
}

async function publicLinkedInMember(url) {
  try {
    return await linkedIn(url, { personal: true });
  } catch {
    const query = 'site:linkedin.com/posts/sergey-novik "Sergey Novik"';
    const searchUrl = 'https://www.bing.com/search?q=' + encodeURIComponent(query);
    const links = await withPage(publicContext, searchUrl, page => page.locator('a[href]').evaluateAll(nodes =>
      nodes.map(node => node.href).filter(href =>
        /^https:\/\/(?:[a-z]+\.)?linkedin\.com\/posts\/sergey-novik_/i.test(href))));
    const posts = [];
    for (const link of [...new Set(links.map(link => link.split('?')[0]))].slice(0, count * 2)) {
      const post = await withPage(publicContext, link, page => page.evaluate(() => {
        const author = document.querySelector('a[href*="/in/sergey-novik"]');
        const text = document.querySelector('.main-feed-activity-card__commentary, .attributed-text-segment-list');
        return author && text?.innerText ? text.innerText : '';
      })).catch(() => '');
      const activity = link.match(/activity-(\d+)/)?.[1];
      if (post) posts.push(record(link, post, activity ? new Date(Number(BigInt(activity) >> 22n)).toISOString() : null));
    }
    if (!posts.length) throw new Error('Публичный поиск не вернул подтверждённых публикаций профиля.');
    return posts;
  }
}

const organizationTokenPath = process.env.LOCALAPPDATA &&
  join(process.env.LOCALAPPDATA, 'ElPixel', 'linkedin-organization-token.dpapi');
const organizationToken = process.env.LINKEDIN_ORGANIZATION_ACCESS_TOKEN ||
  (organizationTokenPath && existsSync(organizationTokenPath)
    ? (await promisify(execFile)(process.env.ELPIXEL_PWSH_PATH || 'pwsh', [
      '-NoProfile', '-NonInteractive', '-Command',
      '$path = Join-Path $env:LOCALAPPDATA "ElPixel/linkedin-organization-token.dpapi"; ' +
      '[Net.NetworkCredential]::new("", (Get-Content -LiteralPath $path -Raw | ConvertTo-SecureString)).Password'
    ], { timeout: 10000 })).stdout.trim()
    : null);
const organizationId = process.env.LINKEDIN_ORGANIZATION_ID || '81725939';
let organizationPosts;

function nativeLinkedInArticle(source) {
  try {
    const url = new URL(source);
    return (url.hostname === 'linkedin.com' || url.hostname.endsWith('.linkedin.com')) &&
      url.pathname.startsWith('/pulse/') ? url.href : null;
  } catch {
    return null;
  }
}

async function loadLinkedInOrganization() {
  if (!/^\d+$/.test(organizationId || '')) throw new Error('Укажите числовой LINKEDIN_ORGANIZATION_ID.');
  const rows = [];
  const url = new URL('https://api.linkedin.com/rest/posts');
  url.search = new URLSearchParams({
    q: 'author', author: 'urn:li:organization:' + organizationId,
    sortBy: 'CREATED', count: '50', viewContext: 'READER'
  });
  const endpoint = url.pathname;
  const origin = url.origin;
  let next = url;
  const visited = new Set();
  while (next && !visited.has(next.href)) {
    visited.add(next.href);
    const response = await fetch(next, {
      headers: {
        Authorization: 'Bearer ' + organizationToken,
        'LinkedIn-Version': process.env.LINKEDIN_API_VERSION || '202611',
        'X-Restli-Protocol-Version': '2.0.0'
      },
      redirect: 'error',
      signal: AbortSignal.timeout(20000)
    });
    if (!response.ok) throw new Error('LinkedIn Posts API вернул HTTP ' + response.status + '.');
    const payload = await response.json();
    for (const item of payload.elements || []) {
      if (!item.id || (item.lifecycleState && item.lifecycleState !== 'PUBLISHED') || item.distribution?.feedDistribution === 'NONE') continue;
      rows.push({
        ...record('https://www.linkedin.com/feed/update/' + item.id + '/', item.commentary || '',
          item.publishedAt || item.createdAt ? new Date(item.publishedAt || item.createdAt).toISOString() : null,
          item.content?.article?.title || ''),
        articleUrl: item.content?.article?.source || null,
        nativeArticleUrl: nativeLinkedInArticle(item.content?.article?.source),
        nativeArticleId: /^urn:li:linkedInArticle:\d+$/.test(item.content?.reference?.id || '')
          ? item.content.reference.id : null
      });
    }
    if (rows.length >= count && rows.filter(post => post.nativeArticleUrl || post.nativeArticleId).length >= count) break;
    const href = payload.paging?.links?.find(link => link.rel === 'next')?.href;
    next = href ? new URL(href, next) : null;
    if (next && (next.origin !== origin || next.pathname !== endpoint)) throw new Error('LinkedIn вернул неожиданную ссылку пагинации.');
  }
  return rows;
}

const companySnapshotPath = process.env.LOCALAPPDATA &&
  join(process.env.LOCALAPPDATA, 'ElPixel', 'linkedin-company-publications.json');
let companySnapshot;

async function linkedInCompany(_url, articles = false) {
  if (!organizationToken) {
    if (!companySnapshotPath || !existsSync(companySnapshotPath)) {
      throw new Error('Нет корпоративного токена или локального файла подтверждённых публикаций.');
    }
    companySnapshot ??= readFile(companySnapshotPath, 'utf8').then(JSON.parse);
    const snapshot = await companySnapshot;
    return (articles ? snapshot.articles : snapshot.posts)
      .map(post => ({ ...post, verifiedOn: snapshot.verifiedOn }));
  }
  organizationPosts ??= loadLinkedInOrganization();
  const posts = await organizationPosts;
  if (!articles) return posts;
  const nativePosts = posts.filter(post => post.nativeArticleUrl || post.nativeArticleId)
    .map(post => ({
      ...post,
      url: post.nativeArticleUrl || post.url,
      sharedAt: post.publishedAt,
      publishedAt: null,
      articleTopicOnly: !post.title
    }));
  return nativePosts;
}

async function facebook() {
  const command = '& .\\Get-ElPixelFacebookPost.ps1 -Count ' + count + ' | ConvertTo-Json -AsArray -Compress';
  const { stdout } = await promisify(execFile)(process.env.ELPIXEL_PWSH_PATH || 'pwsh', ['-NoProfile', '-NonInteractive', '-Command', command],
    { cwd: root, timeout: 90000, maxBuffer: 8 * 1024 * 1024 });
  const posts = JSON.parse(stdout);
  return posts.filter(post => post.Url).map(post =>
    record(post.Url, post.Text || '', new Date(post.PublishedAt).toISOString()));
}

const memberTokenFile = process.env.LOCALAPPDATA &&
  join(process.env.LOCALAPPDATA, 'ElPixel', 'linkedin-member-token.txt');
const memberSource = memberTokenFile && existsSync(memberTokenFile)
  ? async function linkedInMemberApi() {
    const command = '& .\\Get-ElPixelLinkedInMemberPosts.ps1 | ConvertTo-Json -AsArray -Compress';
    const { stdout } = await promisify(execFile)(process.env.ELPIXEL_PWSH_PATH || 'pwsh', ['-NoProfile', '-NonInteractive', '-Command', command],
      { cwd: root, timeout: 90000, maxBuffer: 8 * 1024 * 1024 });
    return stdout.trim() ? JSON.parse(stdout) : [];
  }
  : publicLinkedInMember;

const sources = [
  ['Сайт RU', 'https://el-pixel.by/blog/', blog],
  ['Сайт EN', 'https://el-pixel.com/blog/', blog],
  ['Сайт PL', 'https://el-pixel.pl/blog/', blog],
  ['Instagram RU', 'https://www.instagram.com/elpixel_group/', () => instagram('elpixel_group')],
  ['Instagram EN', 'https://www.instagram.com/elpixel.group/', () => instagram('elpixel.group')],
  ['LinkedIn El Pixel', 'https://www.linkedin.com/company/el-pixel/posts/', linkedInCompany],
  ['LinkedIn Сергей Новик', 'https://www.linkedin.com/in/sergey-novik/recent-activity/all/', memberSource],
  ['Facebook El Pixel', 'https://www.facebook.com/elpixel.bel/', facebook],
  ['Telegram El Pixel', 'https://t.me/s/elpixelgroup', telegram],
  ['Medium', 'https://medium.com/feed/@elpixel', rss],
  ['LinkedIn Articles', 'https://www.linkedin.com/company/el-pixel/posts/?feedView=articles', url => linkedInCompany(url, true)],
  ['DEV Community', 'https://dev.to/elpixel', () => rss('https://dev.to/feed/elpixel')]
].filter(([source]) => !linkedinOnly || source === 'LinkedIn El Pixel' || source === 'LinkedIn Articles');

let results;
try {
  results = await Promise.all(sources.map(async ([source, url, read]) => {
    const coverage = read === memberSource ? (read === publicLinkedInMember ? 'public-only' : 'member-snapshot-api') : undefined;
    try {
      const posts = ordered(await read(url)).slice(0, count);
      return { source, url, status: posts.length ? 'ok' : 'unavailable', coverage, posts };
    } catch (error) {
      return { source, url, status: 'unavailable', coverage, reason: error.message.split('\n')[0], posts: [] };
    }
  }));
} finally {
  await browser?.close();
}

const checkedAt = new Date().toISOString();
const folder = join(root, 'reports');
const dateFormat = new Intl.DateTimeFormat('sv-SE', { timeZone: 'Europe/Minsk', dateStyle: 'short' });
const knownTitles = [
  [/у нас в команде пополнение|we['’]ve got a new team member/i, 'Снеговик пополнил команду El Pixel'],
  [/интеграции с внешними сервисами|внешний сервис снова работает|third-party api (?:integrations|failures)|integracje api: jak chronić|when an api comes back|your api provider is back online/i,
    'Как защитить интеграции с внешними API и восстановить операции после сбоя'],
  [/SGI MENA 2026/i, 'Выставка SGI MENA 2026 в Дубае'],
  [/монорепозиторий.{0,35}перенос|monorepo.{0,40}(?:mov|przenies)|команда предлагает перенести код приложения и сервера в монорепозиторий|your team proposes moving the application and server code into a (?:shared repository|monorepo)/i,
    'Монорепозиторий: стоит ли переносить код и что спросить у команды'],
  [/^students can spend years learning to code/i, 'Чего ожидать студентам в первую неделю работы в IT-компании'],
  [/^на этой неделе устроили в офисе турнир по аэрохоккею/i, 'Турнир по аэрохоккею в офисе El Pixel']
];
async function publicationTopic(source, post) {
  if (!post) return { title: 'Последняя публикация не подтверждена' };
  const opening = (post.title || post.text || '').replace(/\s+/g, ' ').trim();
  const known = knownTitles.find(([pattern]) => pattern.test(opening));
  if (known) return { title: known[1] };

  const excerpt = (post.title || opening.match(/^.{1,160}?[.!?](?=\s|$)/u)?.[0] || opening).slice(0, 160);
  if (!excerpt) return { title: 'Публикация без текста', distinct: source };
  if (/\p{Script=Cyrillic}/u.test(excerpt)) return { title: excerpt };

  if (source !== 'LinkedIn Сергей Новик') {
    const language = source === 'Сайт PL' ? 'pl' : 'en';
    const url = new URL('https://api.mymemory.translated.net/get');
    url.search = new URLSearchParams({ q: excerpt, langpair: language + '|ru' });
    try {
      const response = await fetch(url, { signal: AbortSignal.timeout(6000) });
      const data = await response.json();
      const translated = data.responseData?.translatedText;
      if (response.ok && Number(data.responseStatus) === 200 && /\p{Script=Cyrillic}/u.test(translated || '')) {
        return { title: translated.trim() };
      }
    } catch {
      // Keep the source in the report when translation is unavailable.
    }
  }
  return { title: 'Тема на русском не определена', distinct: source };
}

const displaySources = {
  'LinkedIn Сергей Новик': 'LinkedIn — страница Сергея Новика',
  'LinkedIn El Pixel': 'LinkedIn — страница El Pixel',
  'Instagram RU': 'Instagram — El Pixel RU',
  'Instagram EN': 'Instagram — El Pixel EN'
};
const publications = new Map();
const topics = await Promise.all(results.map(({ source, posts }) => publicationTopic(source, posts[0])));
for (const [index, { source, posts }] of results.entries()) {
  const post = posts[0];
  const { title, distinct } = topics[index];
  const date = post?.publishedAt ? dateFormat.format(new Date(post.publishedAt)) : null;
  const sharedOn = !date && post?.sharedAt ? dateFormat.format(new Date(post.sharedAt)) : null;
  const key = JSON.stringify([title.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, ' ').trim(), distinct]);
  if (!publications.has(key)) publications.set(key, { title, dates: [] });
  const dates = publications.get(key).dates;
  const day = date || sharedOn;
  let entry = dates.find(item => item.date === day);
  if (!entry) {
    entry = { date: day, sources: [] };
    dates.push(entry);
  }
  const sourceLabel = displaySources[source] || source;
  const qualifiers = [];
  if (sharedOn) qualifiers.push('дата поста со статьёй');
  if (post?.verifiedOn) qualifiers.push('проверено ' + post.verifiedOn);
  entry.sources.push(qualifiers.length ? sourceLabel + ' (' + qualifiers.join('; ') + ')' : sourceLabel);
  if (linkedinOnly && post) (entry.urls ??= []).push(post.url);
}
const dateKey = entry => entry.date || entry.sharedOn || '';
const report = [...publications.values()];
for (const topic of report) topic.dates.sort((a, b) => (a.date || '9999').localeCompare(b.date || '9999'));
report.sort((a, b) => {
  const latest = topic => topic.dates.findLast(entry => entry.date);
  return dateKey(latest(b) || {}).localeCompare(dateKey(latest(a) || {}));
});
await mkdir(folder, { recursive: true });
const filename = process.env.ELPIXEL_REPORT_PATH || join(folder, checkedAt.replace(/[:.]/g, '-') + '.json');
if (process.env.ELPIXEL_PUBLICATION_EVIDENCE) {
  const evidence = results.map(({ source, status, posts }) => ({
    source: displaySources[source] || source,
    status,
    posts: posts.map(({ url, title, text, publishedAt }) => ({
      url, title, text, date: publishedAt ? dateFormat.format(new Date(publishedAt)) : null
    }))
  }));
  await writeFile(process.env.ELPIXEL_PUBLICATION_EVIDENCE, JSON.stringify(evidence));
}
await writeFile(filename + '.tmp', JSON.stringify(report, null, 2));
await rename(filename + '.tmp', filename);
for (const { title, dates } of report) {
  console.log(title);
  for (const { date, sharedOn, sources, urls = [] } of dates) {
    console.log([date || (sharedOn ? 'Пост от ' + sharedOn : 'Дата неизвестна'),
      sources.join(', '), ...urls].join(' | '));
  }
}
if (linkedinOnly) {
  for (const { source, reason } of results) {
    if (reason) console.error(source + ' — ' + reason);
  }
}
if (results.some(result => result.status !== 'ok')) process.exitCode = 2;
