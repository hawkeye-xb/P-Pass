/**
 * Site copy — bilingual, same level. English is the default language (served
 * at /), Chinese mirrors at /zh/. Landing copy is canon (Brief §3): do not
 * reword; change only via the copy-review pipeline.
 */

export const LANGS = ['en', 'zh', 'de', 'ja'] as const;
export type Lang = (typeof LANGS)[number];

export const HTML_LANG: Record<Lang, string> = {
  en: 'en',
  zh: 'zh-CN',
  de: 'de',
  ja: 'ja',
};

export const OG_LOCALE: Record<Lang, string> = {
  en: 'en_US',
  zh: 'zh_CN',
  de: 'de_DE',
  ja: 'ja_JP',
};

export const LANG_LABEL: Record<Lang, string> = {
  en: 'EN',
  zh: '中文',
  de: 'DE',
  ja: '日本語',
};

export function langHome(lang: Lang): string {
  return lang === 'en' ? '/' : `/${lang}/`;
}

export function langGuidesHome(lang: Lang): string {
  return lang === 'en' ? '/guides/' : `/${lang}/guides/`;
}

export function stripLangSuffix(id: string): string {
  return id.replace(/-(?:en|de|ja)$/, '');
}

export function guidePath(lang: Lang, idOrSlug: string): string {
  const slug = stripLangSuffix(idOrSlug);
  return lang === 'en' ? `/guides/${slug}/` : `/${lang}/guides/${slug}/`;
}

export const ui = {
  en: {
    'nav.guides': 'Guides',
    'nav.blog': 'Blog',
    'nav.faq': 'FAQ',
    'nav.lang': '中文',
    'nav.langLabel': 'Language',
    'hero.overline': "",
    'hero.h1': "Your family's photos, kept at home.",
    'hero.lede':
      "Every phone in the family — iPhone or Android — backs up automatically to the computer at home. No account, no cloud storage.",
    'hero.tagline': 'A cross-platform family photo hub, without the server setup.',
    'hero.cta': 'Download P-Pass',
    'hero.cta.sub': "Mac with Apple silicon · 64-bit Windows · Android 8.0+ · iPhone",
    'hero.cta.mac': 'Download for Mac',
    'hero.cta.mac.sub': 'Apple silicon',
    'hero.cta.win': 'Download for Windows',
    'hero.cta.win.sub': '64-bit Windows',
    'hero.cta.android': 'Download for Android',
    'hero.cta.android.sub': 'Android 8.0+',
    'hero.cta.alt': 'All downloads and checksums on GitHub Releases',
    'hero.cta.ios': 'Install on iPhone',
    'hero.cta.ios.sub': 'From the App Store · iOS 16+',
    'hero.cta.win.note':
      'The Windows installer is not code-signed. If SmartScreen says "Windows protected your PC", choose More info, then Run anyway.',
    'hero.cta.iphone': 'iPhone (iOS 16 or later): install from the App Store',
    'hero.cta.iphone.other': 'In mainland China: install through TestFlight',
    'hero.cta.iphone.steps': 'How to install',
    'hero.cta.others': 'Also for:',
    'wechat.title': 'Open this page in your browser',
    'wechat.ios': 'WeChat can\'t install apps. Tap ··· at the top right and choose “Open in Safari”.',
    'wechat.android': 'WeChat can\'t download apps. Tap ··· at the top right and choose “Open in Browser”.',
    'wechat.close': 'OK',
    'video.label': 'P-Pass in 30 seconds',
    'video.fallback': "Your browser can't play this video.",
    'video.download': 'Download it (MP4)',
    'pillar1.title': "Set up once, and the whole family is backed up",
    'pillar1.body':
      "Uses a computer you already have at home. Connect each phone by scanning a code or entering a pairing code, then backups run automatically, with status always visible. Not ready to back up everything? Pick a few photos to send, without giving photo access.",
    'pillar2.title': "End-to-end encrypted",
    'pillar2.body':
      "Photos are encrypted the whole way from phone to computer, on any network.",
    'pillar3.title': "Full-resolution originals",
    'pillar3.body':
      "Photos and videos are saved as the original files on your computer, never compressed, and open straight from the folder.",
    'footer.repo': 'GitHub · Open source (AGPL-3.0)',
    'footer.privacy': 'Privacy',
    'footer.terms': 'Terms',
    'footer.changelog': 'Changelog',
    'blog.h1': 'Blog',
    'blog.sub':
      "How we build P-Pass: design trade-offs and engineering notes on backing up phone photos to a computer at home.",
    'blog.empty': 'No posts yet.',
    'blog.description': "P-Pass blog: design trade-offs and engineering notes on family photo backup, including background backup and transfer reliability.",
    'post.back': '← Back to the blog',
    'guides.h1': 'Guides',
    'guides.sub':
      'Step-by-step guides for backing up photos and videos from iPhone and Android to your computer at home.',
    'guides.empty': 'No guides yet.',
    'guides.description':
      'P-Pass user guides: step-by-step setup, folder backup, permissions, and troubleshooting for iPhone, Android, Mac, and Windows.',
    'guide.back': '← Back to guides',
  },
  zh: {
    'nav.guides': '指南',
    'nav.blog': '博客',
    'nav.faq': '常见问题',
    'nav.lang': 'English',
    'nav.langLabel': '语言',
    'hero.overline': '',
    'hero.h1': '全家的照片，存在自己家里。',
    'hero.lede':
      'iPhone 和安卓手机拍的照片，都自动备份到家里同一台电脑。无需注册账号，不使用云存储。',
    'hero.tagline': '跨生态家庭的照片中心，不用自己搭服务器。',
    'hero.cta': '下载 P-Pass',
    'hero.cta.sub': 'Apple 芯片 Mac · 64 位 Windows · Android 8.0+ · iPhone',
    'hero.cta.mac': '下载 Mac 版',
    'hero.cta.mac.sub': 'Apple 芯片',
    'hero.cta.win': '下载 Windows 版',
    'hero.cta.win.sub': '64 位 Windows',
    'hero.cta.android': '下载 Android 版',
    'hero.cta.android.sub': 'Android 8.0+',
    'hero.cta.alt': '也可以从 GitHub Releases 下载',
    'hero.cta.ios': '安装 iPhone 版',
    'hero.cta.ios.sub': '通过 TestFlight · iOS 16+',
    'hero.cta.win.note':
      'Windows 安装包未做代码签名。安装时如果出现「Windows 已保护你的电脑」，点「更多信息」，再点「仍要运行」。',
    'hero.cta.iphone': 'iPhone（iOS 16 及以上）：中国大陆通过 TestFlight 安装',
    'hero.cta.iphone.other': '中国大陆以外：在 App Store 下载',
    'hero.cta.iphone.steps': '安装步骤',
    'hero.cta.others': '其他平台：',
    'wechat.title': '请在浏览器中打开本页',
    'wechat.ios': '微信内无法安装。点右上角「···」，选择「在 Safari 中打开」。',
    'wechat.android': '微信内无法下载。点右上角「···」，选择「在浏览器中打开」。',
    'wechat.close': '知道了',
    'video.label': '30 秒了解 P-Pass',
    'video.fallback': '你的浏览器无法播放这段视频。',
    'video.download': '下载观看（MP4）',
    'pillar1.title': '一次设置，全家自动备份',
    'pillar1.body':
      '用家里已有的电脑。每部手机扫码或输入配对码连接，之后自动备份，状态随时可见。不想一开始就全量备份，可以从相册里挑几张传过去，不用给照片权限。',
    'pillar2.title': '端到端加密',
    'pillar2.body':
      '无论在什么网络下，照片都全程加密传输。',
    'pillar3.title': '原图保存，不压缩',
    'pillar3.body':
      '照片和视频以原始文件存放在家中电脑，在目录中即可直接打开。',
    'footer.repo': 'GitHub 仓库 · AGPL-3.0 开源',
    'footer.privacy': '隐私政策',
    'footer.terms': '使用条款',
    'footer.changelog': '更新日志',
    'blog.h1': '博客',
    'blog.sub': 'P-Pass 的设计取舍与开发记录：怎样把手机照片可靠地备份到家里的电脑。',
    'blog.empty': '暂无文章。',
    'blog.description': 'P-Pass 开发博客：记录家庭本地照片备份的设计取舍，以及 iroh 传输、后台省电、外接硬盘弹出、单向只增不删与多端可靠性排查实录。',
    'post.back': '← 返回博客',
    'guides.h1': '使用指南',
    'guides.sub': '把 iPhone 和安卓手机里的照片、视频可靠备份到家里电脑的分步操作说明。',
    'guides.empty': '暂无指南。',
    'guides.description': 'P-Pass 使用指南：覆盖 iPhone、安卓、Mac 与 Windows 的扫码配对、独立文件夹备份、部分相册权限、外接硬盘存放、删图腾空间及 PhotoPrism 只读挂载操作。',
    'guide.back': '← 返回使用指南',
  },
  de: {
    'nav.guides': 'Anleitungen',
    'nav.blog': 'Blog',
    'nav.faq': 'FAQ',
    'nav.lang': 'DE',
    'nav.langLabel': 'Sprache',
    'hero.overline': '',
    'hero.h1': 'Die Fotos deiner Familie bleiben zu Hause.',
    'hero.lede':
      'Jedes iPhone und Android-Gerät in der Familie sichert automatisch auf den Computer zu Hause. Ohne Konto und ohne Cloud-Speicher.',
    'hero.tagline': 'Eine gemeinsame Fotomediathek für alle Plattformen, ohne eigenen Server einzurichten.',
    'hero.cta': 'P-Pass herunterladen',
    'hero.cta.sub': 'Mac mit Apple Silicon · 64-Bit-Windows · Android 8.0+ · iPhone',
    'hero.cta.mac': 'Für Mac laden',
    'hero.cta.mac.sub': 'Apple Silicon',
    'hero.cta.win': 'Für Windows laden',
    'hero.cta.win.sub': '64-Bit-Windows',
    'hero.cta.android': 'Für Android laden',
    'hero.cta.android.sub': 'Android 8.0+',
    'hero.cta.alt': 'Alle Downloads und Prüfsummen auf GitHub Releases',
    'hero.cta.ios': 'Auf dem iPhone installieren',
    'hero.cta.ios.sub': 'App Store (Verfügbarkeit je nach Region) · iOS 16+',
    'hero.cta.win.note':
      'Das Windows-Installationsprogramm ist nicht code-signiert. Zeigt SmartScreen „Der Computer wurde durch Windows geschützt“, wähle „Weitere Informationen“ und dann „Trotzdem ausführen“.',
    'hero.cta.iphone': 'iPhone (ab iOS 16): App Store (Verfügbarkeit je nach App-Store-Region)',
    'hero.cta.iphone.other': 'Festlandchina: Installation über TestFlight',
    'hero.cta.iphone.steps': 'Installationshinweise (EN)',
    'hero.cta.others': 'Auch für:',
    'wechat.title': 'Diese Seite im Browser öffnen',
    'wechat.ios': 'WeChat kann keine Apps installieren. Tippe oben rechts auf „···“ und wähle „In Safari öffnen“.',
    'wechat.android': 'WeChat kann keine Apps herunterladen. Tippe oben rechts auf „···“ und wähle „Im Browser öffnen“.',
    'wechat.close': 'OK',
    'video.label': 'P-Pass in 30 Sekunden (Englisch)',
    'video.fallback': 'Dein Browser kann dieses Video nicht abspielen.',
    'video.download': 'Video herunterladen (MP4)',
    'pillar1.title': 'Einmal einrichten, die ganze Familie ist gesichert',
    'pillar1.body':
      'Nutzt einen Computer, den du bereits zu Hause hast. Verbinde jedes Handy per QR-Code oder Kopplungscode, danach laufen Backups automatisch und der Status bleibt jederzeit sichtbar. Noch nicht bereit für die ganze Mediathek? Wähle einfach einzelne Fotos zum Senden aus, ohne Fotoberechtigung zu erteilen.',
    'pillar2.title': 'Ende-zu-Ende-verschlüsselt',
    'pillar2.body':
      'Fotos werden auf dem gesamten Weg vom Handy zum Computer Ende-zu-Ende-verschlüsselt übertragen, in jedem Netzwerk.',
    'pillar3.title': 'Originale in voller Auflösung',
    'pillar3.body':
      'Fotos und Videos landen unkomprimiert als normale Originaldateien auf deinem Computer und lassen sich direkt aus dem Ordner öffnen.',
    'footer.repo': 'GitHub · Open Source (AGPL-3.0)',
    'footer.privacy': 'Datenschutz (EN)',
    'footer.terms': 'Nutzungsbedingungen (EN)',
    'footer.changelog': 'Änderungsprotokoll',
    'blog.h1': 'Blog',
    'blog.sub': 'Konzeptentscheidungen und technische Notizen rund um lokales Foto-Backup auf den Computer zu Hause.',
    'blog.empty': 'Noch keine Beiträge.',
    'blog.description': 'P-Pass Blog: Konzeptentscheidungen und technische Notizen zu lokalem Foto-Backup für Familien.',
    'post.back': '← Zurück zum Blog',
    'guides.h1': 'Anleitungen',
    'guides.sub':
      'Schritt-für-Schritt-Anleitungen zum Sichern von Fotos und Videos von iPhone und Android auf deinen Computer zu Hause.',
    'guides.empty': 'Noch keine Anleitungen.',
    'guides.description':
      'P-Pass Anleitungen: Schritt-für-Schritt-Hilfe für iPhone, Android, Mac und Windows zu lokalem Foto-Backup, externen Festplatten und Speicherfreigabe.',
    'guide.back': '← Zurück zu den Anleitungen',
  },
  ja: {
    'nav.guides': 'ガイド',
    'nav.blog': 'ブログ',
    'nav.faq': 'FAQ',
    'nav.lang': '日本語',
    'nav.langLabel': '言語',
    'hero.overline': '',
    'hero.h1': '家族の写真を、自宅のパソコンに。',
    'hero.lede':
      '家族みんなのiPhoneやAndroidで撮った写真を、自宅のパソコンへ自動でバックアップします。アカウント登録もクラウド保存も不要です。',
    'hero.tagline': 'サーバー構築なしで使える、OSを問わない家族の写真バックアップ拠点です。',
    'hero.cta': 'P-Passをダウンロード',
    'hero.cta.sub': 'Appleシリコン搭載Mac · 64ビットWindows · Android 8.0以降 · iPhone',
    'hero.cta.mac': 'Mac版をダウンロード',
    'hero.cta.mac.sub': 'Appleシリコン',
    'hero.cta.win': 'Windows版をダウンロード',
    'hero.cta.win.sub': '64ビットWindows',
    'hero.cta.android': 'Android版をダウンロード',
    'hero.cta.android.sub': 'Android 8.0以降',
    'hero.cta.alt': 'すべてのダウンロードとチェックサム（GitHub Releases）',
    'hero.cta.ios': 'iPhoneにインストール',
    'hero.cta.ios.sub': 'App Storeから入手 · iOS 16以降',
    'hero.cta.win.note':
      'Windows版インストーラーにはコード署名がありません。SmartScreenで「WindowsによってPCが保護されました」と表示された場合は、「詳細情報」を選んで「実行」を押してください。',
    'hero.cta.iphone': 'iPhone（iOS 16以降）：App Storeからインストール',
    'hero.cta.iphone.other': '中国本土：TestFlightからインストール',
    'hero.cta.iphone.steps': 'インストール手順（EN）',
    'hero.cta.others': 'その他の対応環境：',
    'wechat.title': 'ブラウザーでこのページを開いてください',
    'wechat.ios': 'WeChat内ではアプリをインストールできません。右上の「···」をタップして「Safariで開く」を選んでください。',
    'wechat.android': 'WeChat内ではアプリをダウンロードできません。右上の「···」をタップして「ブラウザーで開く」を選んでください。',
    'wechat.close': '閉じる',
    'video.label': '30秒でわかるP-Pass（英語字幕）',
    'video.fallback': 'お使いのブラウザーではこの動画を再生できません。',
    'video.download': '動画をダウンロード（MP4）',
    'pillar1.title': '一度の設定で、家族みんなを自動バックアップ',
    'pillar1.body':
      '自宅にあるパソコンをそのまま使えます。各スマートフォンをQRコードまたはペアリングコードで接続すれば、あとは自動でバックアップが進み、状況もいつでも確認できます。すべてをバックアップする準備ができていない場合は、写真へのアクセス権を与えずに数枚だけ選んで送ることもできます。',
    'pillar2.title': 'エンドツーエンド暗号化',
    'pillar2.body':
      'スマートフォンからパソコンまでの経路全体を暗号化して送信します。どのネットワークからでも同じ仕組みです。',
    'pillar3.title': '元の画質のまま保存',
    'pillar3.body':
      '写真や動画は圧縮されず、そのままのオリジナルファイルとしてパソコンに保存されます。フォルダーから直接開けます。',
    'footer.repo': 'GitHub · オープンソース（AGPL-3.0）',
    'footer.privacy': 'プライバシー (EN)',
    'footer.terms': '利用規約 (EN)',
    'footer.changelog': '変更履歴',
    'blog.h1': 'ブログ',
    'blog.sub': '自宅パソコンへの写真バックアップを支える設計判断と開発記録です。',
    'blog.empty': 'まだ記事がありません。',
    'blog.description': 'P-Passのブログ。家族向けローカル写真バックアップの設計判断や転送の信頼性に関する開発記録を掲載しています。',
    'post.back': '← ブログ一覧へ戻る',
    'guides.h1': 'ガイド',
    'guides.sub': 'iPhoneやAndroidの写真・動画を自宅のパソコンへ確実にバックアップするための手順ガイドです。',
    'guides.empty': 'まだガイドがありません。',
    'guides.description':
      'P-Passの使い方ガイド。iPhone、Android、Mac、Windowsでの写真バックアップ、外付けHDDの運用、端末の空き容量確保、家族での共有手順をまとめています。',
    'guide.back': '← ガイド一覧へ戻る',
  },
} as const;

export type UiKey = keyof (typeof ui)['en'];

export function t(lang: Lang, key: UiKey): string {
  return ui[lang][key] ?? ui.en[key];
}
