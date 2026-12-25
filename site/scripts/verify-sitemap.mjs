#!/usr/bin/env node
/**
 * Build guard (#691, #2099, #2462): fail when the generated sitemap, llms.txt,
 * published content routes, page metadata, or localized copy checks disagree
 * with the build.
 */
import { existsSync, readFileSync, readdirSync, statSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join, relative, sep } from 'node:path';

const dist = fileURLToPath(new URL('../dist/', import.meta.url));
const contentRoot = fileURLToPath(new URL('../src/content/', import.meta.url));
const SITE_URL = 'https://p-pass.hawkeye-xb.com';
const HTML_LANG = { en: 'en', zh: 'zh-CN', de: 'de', ja: 'ja' };
const OG_LOCALE = { en: 'en_US', zh: 'zh_CN', de: 'de_DE', ja: 'ja_JP' };

/** Every HTML page built, as a site path ('/blog/', '/zh/faq/', '/de/', '/'). */
function builtPaths() {
  const walk = (dir) =>
    readdirSync(dir).flatMap((entry) => {
      const full = join(dir, entry);
      return statSync(full).isDirectory() ? walk(full) : [full];
    });

  return new Set(
    walk(dist)
      // index.html only: assets, rss.xml, robots.txt, llms.txt and the Google
      // verification file are not indexable HTML pages.
      .filter((file) => file.endsWith(`${sep}index.html`) || file.endsWith('index.html'))
      .filter((file) => relative(dist, file) !== join('404', 'index.html'))
      .map((file) => {
        const rel = relative(dist, file).split(sep).join('/');
        return `/${rel.replace(/index\.html$/, '')}`;
      }),
  );
}

/** Every <loc> listed by the sitemap index and its slices, as site paths. */
function sitemapPaths() {
  const indexPath = join(dist, 'sitemap-index.xml');
  const index = readFileSync(indexPath, 'utf8');
  const slices = [...index.matchAll(/<loc>([^<]+)<\/loc>/g)].map((m) =>
    m[1].replace(/^https?:\/\/[^/]+/, ''),
  );

  const paths = new Set();
  for (const slice of slices) {
    const file = join(dist, slice.split('/').filter(Boolean).pop());
    for (const [, loc] of readFileSync(file, 'utf8').matchAll(/<loc>([^<]+)<\/loc>/g)) {
      paths.add(loc.replace(/^https?:\/\/[^/]+/, ''));
    }
  }
  return paths;
}

/** Read published markdown entries from a content collection directory. */
function publishedEntries(collection) {
  const dir = join(contentRoot, collection);
  const entries = [];
  for (const file of readdirSync(dir)) {
    if (!file.endsWith('.md')) continue;
    const raw = readFileSync(join(dir, file), 'utf8');
    const match = raw.match(/^---\r?\n([\s\S]*?)\r?\n---/);
    if (!match) continue;
    const fm = match[1];
    if (/^draft:\s*true\b/m.test(fm)) continue;
    const langMatch = fm.match(/^lang:\s*['"]?(en|zh|de|ja)['"]?/m);
    const lang = langMatch ? langMatch[1] : 'zh';
    const slug = file.replace(/\.md$/, '').replace(/-(?:en|de|ja)$/, '');
    const path = lang === 'en' ? `/${collection}/${slug}/` : `/${lang}/${collection}/${slug}/`;
    entries.push({ file, lang, slug, path });
  }
  return entries;
}

/** Extract the <head> block so alternate link checks cannot match nav switcher links. */
function extractHead(html) {
  return html.match(/<head\b[^>]*>[\s\S]*?<\/head>/i)?.[0] ?? '';
}

/** Extract visible page text plus title/description, excluding the language switcher. */
function extractCheckedText(html) {
  const titleMatch = html.match(/<title>([^<]*)<\/title>/i);
  const descMatch = html.match(/<meta name="description" content="([^"]*)"/i);
  const stripped = html
    .replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi, ' ')
    .replace(/<style\b[^>]*>[\s\S]*?<\/style>/gi, ' ')
    .replace(/<div\b[^>]*\bdata-lang-switcher\b[^>]*>[\s\S]*?<\/div>/gi, ' ')
    .replace(/<a\b[^>]*\bdata-lang-switcher\b[^>]*>[\s\S]*?<\/a>/gi, ' ')
    .replace(/<[^>]+>/g, ' ')
    .replace(/\s+/g, ' ');
  return [titleMatch?.[1] ?? '', descMatch?.[1] ?? '', stripped].join(' ');
}

const built = builtPaths();
const listed = sitemapPaths();

const missing = [...built].filter((p) => !listed.has(p)).sort();
const extra = [...listed].filter((p) => !built.has(p)).sort();

if (missing.length || extra.length) {
  console.error('sitemap does not match the built pages:');
  for (const p of missing) console.error(`  missing from sitemap: ${p}`);
  for (const p of extra) console.error(`  listed but not built: ${p}`);
  process.exit(1);
}

// Verify rss.xml and all published blog & guide pages exist in dist.
const rssPath = join(dist, 'rss.xml');
if (!existsSync(rssPath) || readFileSync(rssPath, 'utf8').trim().length === 0) {
  console.error('dist/rss.xml is missing or empty');
  process.exit(1);
}

const blogEntries = publishedEntries('blog');
const guideEntries = publishedEntries('guides');
for (const entry of [...blogEntries, ...guideEntries]) {
  if (!built.has(entry.path)) {
    console.error(`published content page missing from build: ${entry.path} (${entry.file})`);
    process.exit(1);
  }
}

// Verify guide detail pages emit BreadcrumbList, Article JSON-LD, locale tags, and hreflang mirrors.
const guideLangsBySlug = new Map();
for (const guide of guideEntries) {
  const langs = guideLangsBySlug.get(guide.slug) ?? new Set();
  langs.add(guide.lang);
  guideLangsBySlug.set(guide.slug, langs);
}
for (const guide of guideEntries) {
  const htmlPath = join(dist, guide.path.replace(/^\//, ''), 'index.html');
  const html = readFileSync(htmlPath, 'utf8');
  const expectedLang = HTML_LANG[guide.lang];
  const expectedOgLocale = OG_LOCALE[guide.lang];
  if (
    !html.includes('"@type":"BreadcrumbList"') ||
    !html.includes('"@type":"Article"') ||
    !html.includes(`"inLanguage":"${expectedLang}"`)
  ) {
    console.error(`guide page missing BreadcrumbList, Article, or inLanguage JSON-LD: ${guide.path}`);
    process.exit(1);
  }
  if (!html.includes(`<html lang="${expectedLang}"`)) {
    console.error(`guide page has wrong <html lang>: ${guide.path} (expected ${expectedLang})`);
    process.exit(1);
  }
  if (!html.includes(`property="og:locale" content="${expectedOgLocale}"`)) {
    console.error(`guide page has wrong og:locale: ${guide.path} (expected ${expectedOgLocale})`);
    process.exit(1);
  }
  const availableLangs = guideLangsBySlug.get(guide.slug);
  if (availableLangs && availableLangs.size > 1) {
    const head = extractHead(html);
    for (const altLang of availableLangs) {
      const hreflang = HTML_LANG[altLang];
      if (!new RegExp(`<link\\b[^>]*rel="alternate"[^>]*hreflang="${hreflang}"`, 'i').test(head)) {
        console.error(`guide page missing <head> alternate hreflang="${hreflang}": ${guide.path}`);
        process.exit(1);
      }
    }
    if (!/<link\b[^>]*rel="alternate"[^>]*hreflang="x-default"/i.test(head)) {
      console.error(`guide page missing <head> alternate hreflang="x-default": ${guide.path}`);
      process.exit(1);
    }
  }
}

// Verify four-locale landing and guides index pages advertise all locales.
const multiLocaleHubs = [
  '/',
  '/zh/',
  '/de/',
  '/ja/',
  '/guides/',
  '/zh/guides/',
  '/de/guides/',
  '/ja/guides/',
];
for (const pagePath of multiLocaleHubs) {
  const htmlPath = join(dist, pagePath.replace(/^\//, ''), 'index.html');
  const head = extractHead(readFileSync(htmlPath, 'utf8'));
  for (const hreflang of ['en', 'zh-CN', 'de', 'ja', 'x-default']) {
    if (!new RegExp(`<link\\b[^>]*rel="alternate"[^>]*hreflang="${hreflang}"`, 'i').test(head)) {
      console.error(`multi-locale hub missing <head> alternate hreflang="${hreflang}": ${pagePath}`);
      process.exit(1);
    }
  }
}

// Verify /de/ and /ja/ hub pages keep localized nav and (EN) legal labels.
for (const [locale, expectedOg] of [
  ['de', 'de_DE'],
  ['ja', 'ja_JP'],
]) {
  for (const pagePath of [`/${locale}/`, `/${locale}/guides/`]) {
    const htmlPath = join(dist, pagePath.replace(/^\//, ''), 'index.html');
    const html = readFileSync(htmlPath, 'utf8');
    if (!html.includes(`<html lang="${locale}"`)) {
      console.error(`localized hub has wrong <html lang>: ${pagePath}`);
      process.exit(1);
    }
    if (!html.includes(`property="og:locale" content="${expectedOg}"`)) {
      console.error(`localized hub has wrong og:locale: ${pagePath}`);
      process.exit(1);
    }
    if (html.includes(`href="/${locale}/blog/"`) || html.includes(`href="/${locale}/faq/"`)) {
      console.error(`localized hub links to non-existent blog/faq route: ${pagePath}`);
      process.exit(1);
    }
    if (
      !/<a\b[^>]*href="\/privacy\/"[^>]*>[^<]*\(EN\)[^<]*<\/a>/i.test(html) ||
      !/<a\b[^>]*href="\/terms\/"[^>]*>[^<]*\(EN\)[^<]*<\/a>/i.test(html)
    ) {
      console.error(`localized hub missing (EN)-labeled privacy/terms footer links: ${pagePath}`);
      process.exit(1);
    }
  }
}

// Verify every built page has a non-empty meta description.
for (const pagePath of built) {
  const htmlPath = join(dist, pagePath.replace(/^\//, ''), 'index.html');
  const html = readFileSync(htmlPath, 'utf8');
  const descMatch = html.match(/<meta name="description" content="([^"]*)"/i);
  const minDescLen = pagePath.startsWith('/de/') || pagePath.startsWith('/ja/') ? 60 : 30;
  if (!descMatch || descMatch[1].trim().length < minDescLen) {
    console.error(`page has missing or overly short meta description: ${pagePath}`);
    process.exit(1);
  }
}

// Static cross-language leak and forbidden-term assertions on built /de/ and /ja/ HTML.
const englishUiLeaks = [
  'Download for Mac',
  'Download for Windows',
  'Download for Android',
  'Install on iPhone',
  'Back to guides',
  "Your family's photos",
];
const simplifiedOnlyJaRe =
  /[这们为无仅请备码实况释图库电脑网盘载隐页链户账录删传输证权访设选择击关闭启动语说欢谢试买宽终检测错误换扫对储]/;

for (const pagePath of built) {
  const isDe = pagePath.startsWith('/de/');
  const isJa = pagePath.startsWith('/ja/');
  if (!isDe && !isJa) continue;

  const htmlPath = join(dist, pagePath.replace(/^\//, ''), 'index.html');
  const html = readFileSync(htmlPath, 'utf8');
  const checkedText = extractCheckedText(html);

  if (/\b(?:p2p|peer-to-peer)\b/i.test(checkedText)) {
    console.error(`disallowed term found on localized page: ${pagePath}`);
    process.exit(1);
  }
  if (/promo-(?:16x9|3x4)\.(?:mp4|webp)/.test(html)) {
    console.error(`localized page references Chinese promo video cut: ${pagePath}`);
    process.exit(1);
  }
  for (const leak of englishUiLeaks) {
    if (checkedText.includes(leak)) {
      console.error(`English UI leak (${leak}) found on localized page: ${pagePath}`);
      process.exit(1);
    }
  }

  if (/[\u2014\u2013]/.test(checkedText)) {
    console.error(`em/en dash found on localized page: ${pagePath}`);
    process.exit(1);
  }
  if (isDe) {
    if (/[\u4e00-\u9fff\u3000-\u303f\uff00-\uffef]/.test(checkedText)) {
      console.error(`unexpected CJK or full-width characters found on German page: ${pagePath}`);
      process.exit(1);
    }
    if (/\b(?:nahtlos\w*|mühelos\w*|eur(?:e|em|en|er|es)|euer)\b|\bihr\s+koppelt\b|Jede Neuinstallation|null offene Handles/i.test(checkedText)) {
      console.error(`disallowed German phrasing found on page: ${pagePath}`);
      process.exit(1);
    }
  }

  if (isJa) {
    if (simplifiedOnlyJaRe.test(checkedText)) {
      console.error(`unexpected Simplified Chinese character found on Japanese page: ${pagePath}`);
      process.exit(1);
    }
    if (/原画|スマートフォン|フォルダー|ブラウザー|ビューアー|シームレス/.test(checkedText)) {
      console.error(`disallowed Japanese phrasing found on page: ${pagePath}`);
      process.exit(1);
    }
  }
}

// Verify generated llms.txt exists, contains required entries & published guide URLs, and has no forbidden terms.
const llmsPath = join(dist, 'llms.txt');
if (!existsSync(llmsPath)) {
  console.error('dist/llms.txt is missing');
  process.exit(1);
}
const llms = readFileSync(llmsPath, 'utf8');
const requiredTokens = [
  SITE_URL,
  `${SITE_URL}/guides/`,
  `${SITE_URL}/zh/guides/`,
  `${SITE_URL}/de/`,
  `${SITE_URL}/de/guides/`,
  `${SITE_URL}/ja/`,
  `${SITE_URL}/ja/guides/`,
  'Apple silicon',
  'Windows',
  'Android',
  'iPhone',
];
for (const token of requiredTokens) {
  if (!llms.includes(token)) {
    console.error(`dist/llms.txt is missing required content: ${token}`);
    process.exit(1);
  }
}
for (const guide of guideEntries) {
  const url = `${SITE_URL}${guide.path}`;
  if (!llms.includes(url)) {
    console.error(`dist/llms.txt is missing published guide URL: ${url}`);
    process.exit(1);
  }
}
if (/\b(?:p2p|peer-to-peer)\b/i.test(llms)) {
  console.error('dist/llms.txt contains disallowed wording');
  process.exit(1);
}

console.log(
  `sitemap matches the build: ${built.size} pages (${blogEntries.length} blog, ${guideEntries.length} guides, llms.txt ok)`,
);
