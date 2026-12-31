import { getCollection } from 'astro:content';
import {
  APP_STORE_URL,
  GITHUB_URL,
  MIRROR_ANDROID,
  MIRROR_MAC,
  MIRROR_WINDOWS,
  RELEASES_URL,
  SITE_DESCRIPTION,
  SITE_URL,
  TESTFLIGHT_URL,
} from '../consts';
import { FAQ, faqAnswerText } from '../i18n/faq';
import { guidePath, ui, type Lang } from '../i18n/ui';

export async function GET() {
  const faqById = new Map(
    FAQ.en.flatMap((group) => group.items.map((item) => [item.id, item] as const)),
  );
  const faqText = (id: string) => {
    const item = faqById.get(id);
    if (!item) {
      throw new Error(`Missing FAQ item in llms.txt generator: ${id}`);
    }
    return faqAnswerText(item.a);
  };

  const langOrder: Record<Lang, number> = { en: 0, zh: 1, de: 2, ja: 3 };
  const guides = (await getCollection('guides', ({ data }) => !data.draft)).sort((a, b) => {
    const dateDiff = b.data.date.valueOf() - a.data.date.valueOf();
    if (dateDiff !== 0) return dateDiff;
    const langDiff = langOrder[a.data.lang] - langOrder[b.data.lang];
    if (langDiff !== 0) return langDiff;
    return a.id.localeCompare(b.id);
  });

  const guideLines = guides.map((guide) => {
    const url = `${SITE_URL}${guidePath(guide.data.lang, guide.id)}`;
    const desc = guide.data.description ? `: ${guide.data.description}` : '';
    return `- [${guide.data.title}](${url})${desc}`;
  });

  const lines = [
    '# P-Pass',
    '',
    `> ${SITE_DESCRIPTION.en} ${ui.en['pillar3.body']}`,
    '',
    '## What it does',
    '',
    `- ${ui.en['pillar1.title']}: ${ui.en['pillar1.body']}`,
    `- ${ui.en['pillar2.title']}: ${ui.en['pillar2.body']}`,
    `- ${ui.en['pillar3.title']}: ${ui.en['pillar3.body']}`,
    `- Automatic and selective backup: Back up by album, folder, or start date, or pick a few photos to send without granting full photo library access; mobile backup tracks three stages (preparing, transferring, computer confirmation) with incomplete-item details and single-item retry.`,
    `- Shared family albums and per-device filtering: Filter by source device and organize shared family albums (deleting an album only removes references, never original files).`,
    `- Live Photos and Motion Photos: Automatically paired with a LIVE badge, playable directly, and saved back in native format (including iPhone Wi-Fi backfill for existing shots).`,
    `- On-demand original viewing and video streaming: View full-resolution originals on demand across desktop and mobile (desktop full-screen viewer with original zoom, 1440px previews, HEIC/RAW support, and file-manager reveal; mobile one-tap immersive full-screen viewer, with a centered floating frosted dock, original size, photo details, and one-handed remove-and-advance on iOS); computer and phones stream videos on demand.`,
    `- Offline mobile browsing and batch save-back: Browse indexed libraries and albums offline on your phone and batch-save or share items back to the system library.`,
    `- Safe phone space cleanup (iOS & Android 11+): Check that the original file exists on the home computer with matching size before moving verified phone copies to system Recently Deleted / Trash (protecting favorites), and remove single or batch-selected backed-up items from the phone without affecting the computer copy.`,
    `- iOS free trial and one-time unlock: ${faqText('ios-unlock')}`,
    `- Cross-platform background continuation: Android backs up in the background on Wi-Fi; iPhone supports overnight continuation on power + Wi-Fi, and iOS 26+ continues hand-picked transfers with Dynamic Island / lock-screen progress.`,
    `- External drives and library relocation: Store photos on an external drive (eject safely when idle) or relocate the whole library from desktop without re-pairing phones.`,
    `- Multi-language interface: Switch between Follow System, English, and Chinese on desktop and Android; iOS additionally supports German and Japanese.`,
    `- Data path: ${faqText('where-photos-go')}`,
    `- One-way backup: ${faqText('phone-delete')}`,
    `- Cost and license: ${faqText('cost')}`,
    '',
    '## Supported platforms and boundaries',
    '',
    `- Supported platforms: ${ui.en['hero.cta.sub']}.`,
    `- Platform details: ${faqText('supported-devices')}`,
    `- Windows installer note: ${ui.en['hero.cta.win.note']}`,
    `- Network & battery: ${faqText('mobile-data')}`,
    `- Computer requirement: ${faqText('computer-on')}`,
    '',
    '## Pages',
    '',
    `- Home (English): ${SITE_URL}/`,
    `- 首页（中文）: ${SITE_URL}/zh/`,
    `- Startseite (Deutsch): ${SITE_URL}/de/`,
    `- ホーム（日本語）: ${SITE_URL}/ja/`,
    `- Guides (English): ${SITE_URL}/guides/`,
    `- 使用指南（中文）: ${SITE_URL}/zh/guides/`,
    `- Anleitungen (Deutsch): ${SITE_URL}/de/guides/`,
    `- ガイド（日本語）: ${SITE_URL}/ja/guides/`,
    `- FAQ (English): ${SITE_URL}/faq/`,
    `- 常见问题（中文）: ${SITE_URL}/zh/faq/`,
    `- Blog (English): ${SITE_URL}/blog/`,
    `- 博客（中文）: ${SITE_URL}/zh/blog/`,
    `- Privacy (English): ${SITE_URL}/privacy/`,
    `- 隐私政策（中文）: ${SITE_URL}/zh/privacy/`,
    `- Terms (English): ${SITE_URL}/terms/`,
    `- 使用条款（中文）: ${SITE_URL}/zh/terms/`,
    '',
    '## Guides',
    '',
    ...(guideLines.length > 0 ? guideLines : ['- No guides published yet.']),
    '',
    '## Downloads',
    '',
    `- Download page (all platforms): ${SITE_URL}`,
    `- Download page (Chinese): ${SITE_URL}/zh/`,
    `- Download page (German): ${SITE_URL}/de/`,
    `- Download page (Japanese): ${SITE_URL}/ja/`,
    `- macOS (Apple silicon): ${MIRROR_MAC}`,
    `- Windows (64-bit): ${MIRROR_WINDOWS}`,
    `- Android (8.0+): ${MIRROR_ANDROID}`,
    `- iPhone (App Store): ${APP_STORE_URL}`,
    `- iPhone (TestFlight, mainland China): ${TESTFLIGHT_URL}`,
    `- GitHub Releases (all builds and checksums): ${RELEASES_URL}`,
    `- Source repository (AGPL-3.0): ${GITHUB_URL}`,
    '',
    '## Languages',
    '',
    '- English is served at the root (/); Chinese is under /zh/; German landing and guides are under /de/; Japanese landing and guides are under /ja/.',
    '',
  ];

  return new Response(lines.join('\n'), {
    headers: {
      'Content-Type': 'text/plain; charset=utf-8',
    },
  });
}
