import type { Lang } from './i18n/ui';

export const SITE_URL = 'https://p-pass.hawkeye-xb.com';
export const GITHUB_URL = 'https://github.com/hawkeye-xb/P-Pass';
export const RELEASES_URL = `${GITHUB_URL}/releases/latest`;

// Project social accounts. English pages only: both are unreachable from
// mainland China, so the zh pages do not link them.
export const BLUESKY_URL = 'https://bsky.app/profile/p-pass.hawkeye-xb.com';
export const YOUTUBE_URL = 'https://www.youtube.com/@p-pass-photos';

// Download mirror for the zh page: GitHub release assets are often unreachable
// from mainland China. Fixed file names, overwritten on every release (manual
// upload to Cloudflare R2, see the release checklist in the business repo).
export const MIRROR_BASE = 'https://p-pass-dl.hawkeye-xb.com';
export const MIRROR_MAC = `${MIRROR_BASE}/P-Pass-latest.dmg`;
export const MIRROR_ANDROID = `${MIRROR_BASE}/P-Pass-latest.apk`;
export const MIRROR_WINDOWS = `${MIRROR_BASE}/P-Pass-latest.exe`;

// iPhone ships on the App Store. A region-less link follows the visitor's own
// storefront, which is what we want wherever P-Pass is listed; it is in the
// US, Hong Kong and UK storefronts, not in mainland China.
export const APP_STORE_URL = 'https://apps.apple.com/app/id6822143047';

// Mainland China has no App Store listing, so the zh pages keep the TestFlight
// public link as their iPhone channel. Single place to replace.
export const TESTFLIGHT_URL = 'https://testflight.apple.com/join/htBATauc';

// Canon copy (Brief §3) — one entry per language, same level.
export const SITE_TITLE: Record<Lang, string> = {
  en: 'P-Pass — iPhone and Android photo backup to your home computer',
  zh: 'P-Pass — iPhone 和安卓照片自动备份到家里的电脑',
  de: 'P-Pass: Foto-Backup von iPhone und Android auf deinen Computer zu Hause',
  ja: 'P-Pass | iPhoneとAndroidの写真を自宅のパソコンへ自動バックアップ',
};

export const SITE_DESCRIPTION: Record<Lang, string> = {
  en: 'Photo backup for families: photos from iPhone and Android phones back up automatically to the computer at home. No account, no cloud storage. Open source and end-to-end encrypted.',
  zh: 'P-Pass 是开源的家庭本地照片备份工具：把 iPhone 和安卓手机的照片、实况照片与 4K 视频自动原图存进家里 Mac 或 Windows 电脑的普通文件夹，无需账号、无云存储，全程端到端加密，支持核对落盘后安全释放手机空间。',
  de: 'Lokales Foto-Backup für Familien: Fotos und Videos von iPhone und Android werden automatisch in normale Ordner auf deinem Mac oder Windows-PC gesichert. Ohne Konto, ohne Cloud-Speicher, Open Source und Ende-zu-Ende-verschlüsselt.',
  ja: '家族向けのローカル写真バックアップツール。iPhoneやAndroidの写真、Live Photos、4K動画を自宅のMacやWindowsパソコンの通常フォルダーへ元の画質のまま自動保存します。アカウント登録やクラウド保存は不要で、オープンソースかつエンドツーエンド暗号化に対応しています。',
};
