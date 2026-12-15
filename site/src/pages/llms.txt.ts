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
import { ui } from '../i18n/ui';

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

  const guides = (await getCollection('guides', ({ data }) => !data.draft)).sort((a, b) => {
    const dateDiff = b.data.date.valueOf() - a.data.date.valueOf();
    if (dateDiff !== 0) return dateDiff;
    return a.data.lang === b.data.lang ? 0 : a.data.lang === 'en' ? -1 : 1;
  });

  const guideLines = guides.map((guide) => {
    const url =
      guide.data.lang === 'en'
        ? `${SITE_URL}/guides/${guide.id.replace(/-en$/, '')}/`
        : `${SITE_URL}/zh/guides/${guide.id}/`;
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
    `- Automatic and selective backup: Back up by album, folder, or start date, or pick a few photos to send without granting full photo library access.`,
    `- Shared family albums and per-device filtering: Filter by source device and organize shared family albums (deleting an album only removes references, never original files).`,
    `- Live Photos and Motion Photos: Automatically paired with a LIVE badge, playable directly, and saved back in native format (including iPhone Wi-Fi backfill for existing shots).`,
    `- On-demand original viewing and video streaming: View full-resolution originals on demand across desktop and mobile (desktop full-screen viewer with original zoom, 1440px previews, HEIC/RAW support, and file-manager reveal; mobile one-tap immersive full-screen viewer); computer and phones stream videos on demand.`,
    `- Offline mobile browsing and batch save-back: Browse indexed libraries and albums offline on your phone and batch-save or share items back to the system library.`,
    `- Safe phone space cleanup (iOS & Android 11+): Check that the original file exists on the home computer with matching size before freeing phone storage (protecting favorites), and remove single or batch-selected backed-up items from the phone without affecting the computer copy.`,
    `- iOS free trial and one-time unlock: On iOS, after the base free trial expires, users who have not used it yet can enable a one-time free grace extension to keep backing up and freeing phone space; after that grace period ends, those actions require a one-time purchase, while already backed-up photos remain permanently viewable and saveable back to the phone.`,
    `- Cross-platform background continuation: Android backs up in the background on Wi-Fi; iPhone supports overnight continuation on power + Wi-Fi, and iOS 26+ continues hand-picked transfers with Dynamic Island / lock-screen progress.`,
    `- External drives and library relocation: Store photos on an external drive (eject safely when idle) or relocate the whole library from desktop without re-pairing phones.`,
    `- Bilingual interface: Switch between Follow System, English, and Chinese on both desktop and mobile.`,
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
    `- Guides (English): ${SITE_URL}/guides/`,
    `- 使用指南（中文）: ${SITE_URL}/zh/guides/`,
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
    `- Download page (中文): ${SITE_URL}/zh/`,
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
    '- English is served at the root (/); Chinese is mirrored under /zh/.',
    '',
  ];

  return new Response(lines.join('\n'), {
    headers: {
      'Content-Type': 'text/plain; charset=utf-8',
    },
  });
}
