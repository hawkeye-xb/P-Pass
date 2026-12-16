/**
 * JSON-LD builders (#691). Facts are read from the same sources the pages
 * render from — consts.ts and i18n/faq.ts — so a copy edit cannot leave the
 * structured data describing a different product.
 *
 * Only the platforms that actually ship are claimed: macOS, Windows, Android,
 * and iOS (App Store, or TestFlight in mainland China). Adding a platform
 * here before it ships would be a claim about the product that the product
 * cannot back up.
 */
import {
  APP_STORE_URL,
  BLUESKY_URL,
  GITHUB_URL,
  RELEASES_URL,
  SITE_DESCRIPTION,
  SITE_URL,
  TESTFLIGHT_URL,
  YOUTUBE_URL,
} from './consts';
import { FAQ, FAQ_TITLE, faqAnswerText } from './i18n/faq';
import type { Lang } from './i18n/ui';

export interface JsonLd {
  '@context': string;
  '@type'?: string;
  '@graph'?: Record<string, unknown>[];
  [key: string]: unknown;
}

export function softwareApplication(lang: Lang): JsonLd {
  const pageUrl = lang === 'zh' ? `${SITE_URL}/zh/` : `${SITE_URL}/`;
  const sameAs = lang === 'zh' ? [GITHUB_URL] : [GITHUB_URL, BLUESKY_URL, YOUTUBE_URL];
  const freeDescription =
    lang === 'zh'
      ? '家庭照片备份软件的 macOS、Windows 桌面端与 Android 客户端：照片自动备份到家中的电脑，无需注册账号，不使用云存储。开源（AGPL-3.0），端到端加密。'
      : 'macOS, Windows, and Android clients for P-Pass family photo backup: back up photos automatically to the computer at home with no account and no cloud storage. Open source (AGPL-3.0) and end-to-end encrypted.';
  const iosTerms =
    lang === 'zh'
      ? 'iOS 版通过 App Store 分发（中国大陆通过 TestFlight）：从第一张照片成功备份起算 30 天基础免费试用；基础试用到期后仅暂停新增备份与手机空间清理，可手动启用尚未用过的一次 7 天免费宽限或选择个人/家庭一次性终身买断恢复；7 天宽限也到期后同样暂停新增备份与手机空间清理，此时须通过个人或家庭一次性终身买断恢复（具体价格以所在区 App Store 为准）；上述只读阶段下，已备份到电脑的照片始终可免费查看和存回手机。'
      : 'iOS app (App Store; TestFlight in mainland China): includes a 30-day base free trial starting from the first backed-up photo. When the base trial ends, only new backups and phone space cleanup pause, and you can manually activate a one-time 7-day free grace extension or make an optional one-time Personal or Family lifetime unlock to resume them. Once the 7-day grace period also ends, new backups and phone space cleanup pause again and require an active one-time Personal or Family lifetime unlock to resume (see local App Store). In both read-only states, photos already backed up to your computer always remain free to view and save back to your phone.';

  return {
    '@context': 'https://schema.org',
    '@graph': [
      {
        '@type': 'SoftwareApplication',
        '@id': `${pageUrl}#software-free`,
        name: 'P-Pass',
        description: freeDescription,
        url: pageUrl,
        applicationCategory: 'MultimediaApplication',
        operatingSystem: 'macOS, Windows, Android',
        offers: {
          '@type': 'Offer',
          name:
            lang === 'zh'
              ? 'macOS、Windows 与 Android 免费客户端'
              : 'Free clients for macOS, Windows, and Android',
          price: '0',
          priceCurrency: 'USD',
          url: RELEASES_URL,
          description:
            lang === 'zh'
              ? '适用于 macOS、Windows 桌面端、Android 客户端与 AGPL-3.0 开源代码下载及自建。'
              : 'Covers the macOS, Windows, and Android clients and AGPL-3.0 source code.',
        },
        license: 'https://www.gnu.org/licenses/agpl-3.0.html',
        downloadUrl: RELEASES_URL,
        sameAs,
      },
      {
        '@type': 'SoftwareApplication',
        '@id': `${pageUrl}#software-ios`,
        name: lang === 'zh' ? 'P-Pass（iOS 版）' : 'P-Pass for iOS',
        description: `${SITE_DESCRIPTION[lang]} ${iosTerms}`,
        url: pageUrl,
        applicationCategory: 'MultimediaApplication',
        operatingSystem: 'iOS',
        additionalProperty: {
          '@type': 'PropertyValue',
          name: lang === 'zh' ? 'iOS 试用与买断说明' : 'iOS trial and one-time unlock',
          value: iosTerms,
        },
        license: 'https://www.gnu.org/licenses/agpl-3.0.html',
        downloadUrl: lang === 'zh' ? TESTFLIGHT_URL : APP_STORE_URL,
        sameAs,
      },
    ],
  };
}

export function faqPage(lang: Lang): JsonLd {
  return {
    '@context': 'https://schema.org',
    '@type': 'FAQPage',
    name: FAQ_TITLE[lang],
    mainEntity: FAQ[lang].flatMap((group) =>
      group.items.map((item) => ({
        '@type': 'Question',
        name: item.q,
        acceptedAnswer: { '@type': 'Answer', text: faqAnswerText(item.a) },
      })),
    ),
  };
}

export function organization(): JsonLd {
  return {
    '@context': 'https://schema.org',
    '@type': 'Organization',
    name: 'P-Pass',
    url: `${SITE_URL}/`,
    logo: `${SITE_URL}/icons/icon-carbon.svg`,
    sameAs: [GITHUB_URL, BLUESKY_URL, YOUTUBE_URL],
  };
}

export interface ArticleInput {
  lang: Lang;
  title: string;
  description: string;
  date: Date;
  path: string;
}

function postingSchema(type: 'BlogPosting' | 'Article', input: ArticleInput): JsonLd {
  const url = `${SITE_URL}${input.path}`;
  const org = {
    '@type': 'Organization',
    name: 'P-Pass',
    url: `${SITE_URL}/`,
  };
  return {
    '@context': 'https://schema.org',
    '@type': type,
    headline: input.title,
    description: input.description,
    datePublished: input.date.toISOString(),
    inLanguage: input.lang === 'zh' ? 'zh-CN' : 'en',
    mainEntityOfPage: { '@type': 'WebPage', '@id': url },
    url,
    author: org,
    publisher: {
      ...org,
      logo: {
        '@type': 'ImageObject',
        url: `${SITE_URL}/icons/icon-carbon.svg`,
      },
    },
    image: `${SITE_URL}/og-cover.png`,
  };
}

export function blogPosting(input: ArticleInput): JsonLd {
  return postingSchema('BlogPosting', input);
}

export function article(input: ArticleInput): JsonLd {
  return postingSchema('Article', input);
}

export function breadcrumb(trail: { name: string; path: string }[]): JsonLd {
  return {
    '@context': 'https://schema.org',
    '@type': 'BreadcrumbList',
    itemListElement: trail.map((step, index) => ({
      '@type': 'ListItem',
      position: index + 1,
      name: step.name,
      item: `${SITE_URL}${step.path}`,
    })),
  };
}
