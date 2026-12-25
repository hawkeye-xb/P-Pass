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
import { FAQ, FAQ_TITLE, faqAnswerText, type FaqLang } from './i18n/faq';
import { HTML_LANG, langHome, type Lang } from './i18n/ui';

export interface JsonLd {
  '@context': string;
  '@type'?: string;
  '@graph'?: Record<string, unknown>[];
  [key: string]: unknown;
}

const FREE_DESCRIPTION: Record<Lang, string> = {
  en: 'macOS, Windows, and Android clients for P-Pass family photo backup: back up photos automatically to the computer at home with no account and no cloud storage. Open source (AGPL-3.0) and end-to-end encrypted.',
  zh: '家庭照片备份软件的 macOS、Windows 桌面端与 Android 客户端：照片自动备份到家中的电脑，无需注册账号，不使用云存储。开源（AGPL-3.0），端到端加密。',
  de: 'macOS-, Windows- und Android-Clients von P-Pass für das lokale Foto-Backup zu Hause: Fotos werden automatisch auf deinem Computer gesichert, ohne Konto und ohne Cloud-Speicher. Open Source (AGPL-3.0) und Ende-zu-Ende-verschlüsselt.',
  ja: '自宅のパソコンへ写真を自動バックアップするmacOS・Windows・Android向けクライアントです。アカウント登録やクラウド保存を使わず、オープンソース（AGPL-3.0）かつエンドツーエンド暗号化で動作します。',
};

const FREE_OFFER_NAME: Record<Lang, string> = {
  en: 'Free clients for macOS, Windows, and Android',
  zh: 'macOS、Windows 与 Android 免费客户端',
  de: 'Kostenlose Clients für macOS, Windows und Android',
  ja: 'macOS・Windows・Android向け無料クライアント',
};

const FREE_OFFER_DESCRIPTION: Record<Lang, string> = {
  en: 'Covers the macOS, Windows, and Android clients and AGPL-3.0 source code.',
  zh: '适用于 macOS、Windows 桌面端、Android 客户端与 AGPL-3.0 开源代码下载及自建。',
  de: 'Umfasst die Apps für macOS, Windows und Android sowie den AGPL-3.0-Quellcode.',
  ja: 'macOS、Windows、Android向けアプリとAGPL-3.0のソースコードを含みます。',
};

const IOS_NAME: Record<Lang, string> = {
  en: 'P-Pass for iOS',
  zh: 'P-Pass（iOS 版）',
  de: 'P-Pass für iOS',
  ja: 'P-Pass（iOS版）',
};

const IOS_PROPERTY_NAME: Record<Lang, string> = {
  en: 'iOS trial and one-time unlock',
  zh: 'iOS 试用与买断说明',
  de: 'iOS-Testphase und einmalige Freischaltung',
  ja: 'iOS版の試用期間と買い切りアンロック',
};

const IOS_TERMS: Record<Lang, string> = {
  en: 'iOS app (App Store; TestFlight in mainland China): includes a 30-day base free trial starting from the first backed-up photo. When the base trial ends, only new backups and phone space cleanup pause, and you can manually activate a one-time 7-day free grace extension or make an optional one-time Personal or Family lifetime unlock to resume them. Once the 7-day grace period also ends, new backups and phone space cleanup pause again and require an active one-time Personal or Family lifetime unlock to resume (see local App Store). In both read-only states, photos already backed up to your computer always remain free to view and save back to your phone.',
  zh: 'iOS 版通过 App Store 分发（中国大陆通过 TestFlight）：从第一张照片成功备份起算 30 天基础免费试用；基础试用到期后仅暂停新增备份与手机空间清理，可手动启用尚未用过的一次 7 天免费宽限或选择个人/家庭一次性终身买断恢复；7 天宽限也到期后同样暂停新增备份与手机空间清理，此时须通过个人或家庭一次性终身买断恢复（具体价格以所在区 App Store 为准）；上述只读阶段下，已备份到电脑的照片始终可免费查看和存回手机。',
  de: 'iOS-App (App Store, Verfügbarkeit je nach App-Store-Region; in Festlandchina über TestFlight): Ab dem ersten gesicherten Foto läuft eine 30-tägige kostenlose Testphase. Nach Ablauf pausieren nur neue Backups und die Speicherfreigabe auf dem iPhone; du kannst einmalig eine kostenlose 7-tägige Verlängerung aktivieren oder neue Backups und die Speicherfreigabe per einmaliger Freischaltung für dich allein oder über die Apple-Familienfreigabe dauerhaft weiternutzen. Nach Ablauf der 7-tägigen Verlängerung pausieren neue Backups und die Speicherfreigabe erneut und lassen sich nur durch eine einmalige Einzel- oder Apple-Familienfreigabe-Freischaltung fortsetzen (aktueller Betrag im jeweiligen App Store). In beiden Nur-Lese-Phasen bleiben bereits auf deinem Computer gesicherte Fotos jederzeit kostenlos sichtbar und lassen sich zurück auf dein iPhone speichern.',
  ja: 'iOS版はApp Storeで配信しています（中国本土はTestFlight）。最初の1枚をバックアップした時点から30日間の無料試用期間が始まります。期間終了後は新規バックアップと空き容量の確保のみが一時停止します。1回限りの7日間無料延長を手動で有効にするか、個人またはAppleのファミリー共有に対応した買い切りアンロックで継続利用できます（金額は各地域のApp Storeに表示されます）。パソコンに保存済みの写真は、いつでも無料で閲覧し、スマホへ保存し直せます。',
};

export function softwareApplication(lang: Lang): JsonLd {
  const pageUrl = `${SITE_URL}${langHome(lang)}`;
  const sameAs = lang === 'zh' ? [GITHUB_URL] : [GITHUB_URL, BLUESKY_URL, YOUTUBE_URL];

  return {
    '@context': 'https://schema.org',
    '@graph': [
      {
        '@type': 'SoftwareApplication',
        '@id': `${pageUrl}#software-free`,
        name: 'P-Pass',
        description: FREE_DESCRIPTION[lang],
        url: pageUrl,
        applicationCategory: 'MultimediaApplication',
        operatingSystem: 'macOS, Windows, Android',
        offers: {
          '@type': 'Offer',
          name: FREE_OFFER_NAME[lang],
          price: '0',
          priceCurrency: 'USD',
          url: RELEASES_URL,
          description: FREE_OFFER_DESCRIPTION[lang],
        },
        license: 'https://www.gnu.org/licenses/agpl-3.0.html',
        downloadUrl: RELEASES_URL,
        sameAs,
      },
      {
        '@type': 'SoftwareApplication',
        '@id': `${pageUrl}#software-ios`,
        name: IOS_NAME[lang],
        description: `${SITE_DESCRIPTION[lang]} ${IOS_TERMS[lang]}`,
        url: pageUrl,
        applicationCategory: 'MultimediaApplication',
        operatingSystem: 'iOS',
        additionalProperty: {
          '@type': 'PropertyValue',
          name: IOS_PROPERTY_NAME[lang],
          value: IOS_TERMS[lang],
        },
        license: 'https://www.gnu.org/licenses/agpl-3.0.html',
        downloadUrl: lang === 'zh' ? TESTFLIGHT_URL : APP_STORE_URL,
        sameAs,
      },
    ],
  };
}

export function faqPage(lang: FaqLang): JsonLd {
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
    inLanguage: HTML_LANG[input.lang],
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
