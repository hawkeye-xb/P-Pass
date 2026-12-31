# P-Pass

[中文版](README.zh.md)

Photo backup for families: iPhone and Android phones back up automatically to a computer in your own home, and everyone in the family can browse across devices. There is no cloud storage and no account required. Original files are the source of truth, and the index can be rebuilt from them at any time.

**Roadmap & status**: [docs/ROADMAP.md](docs/ROADMAP.md) · **Website**: [p-pass.hawkeye-xb.com](https://p-pass.hawkeye-xb.com/) ([FAQ](https://p-pass.hawkeye-xb.com/faq/) · [Guides](https://p-pass.hawkeye-xb.com/guides/)) · [Bluesky](https://bsky.app/profile/p-pass.hawkeye-xb.com) · [YouTube](https://www.youtube.com/@p-pass-photos)

![P-Pass overview: phone auto-backup, home computer desktop app, and plain original folders](docs/images/overview-triptych.png)

## Features

- **Automatic and selective backup**: Photos and videos from your phones are end-to-end encrypted and sent straight to your computer at home; back up by album, by folder, or from a chosen start date, or pick a few photos to send anytime without granting full photo library access. Mobile backup tracks three stages (preparing, transferring, and computer confirmation) with incomplete-item details and single-item retry.
- **Original files, no extra storage overhead**: Every photo and video is saved as a plain original file in a normal folder on your computer—never compressed, with no cloud copies—and deleting photos from your phone never deletes backups on your computer.
- **Shared family albums and per-device filtering**: Filter the timeline by source device, or create and manage shared family albums where deleting an album removes only the references and never the original files.
- **Live Photos and Motion Photos**: Apple Live Photos and Android Motion Photos are automatically paired and folded with a `LIVE` badge, play directly in place, and save back to your phone's library in their native format; iPhone supports instant upload for new shots and Wi-Fi-only backfill for older ones.
- **On-demand original viewing and video streaming**: View full-resolution originals on demand across desktop and mobile (with high-res zoom/pan, 1440px previews, HEIC/RAW support, and file-manager reveal on desktop; one-tap immersive full-screen viewing on mobile, plus a centered floating frosted dock with original size, photo details, and one-handed remove-and-advance on iOS); both computer and phones stream videos on demand without taking up extra disk space.
- **Offline mobile browsing and batch save-back**: Phones keep a local offline index and bounded cache so you can browse your backed-up library and albums even when your computer is offline, and batch-save or share multiple items back to your phone.
- **Safe phone space cleanup (iOS & Android 11+)**: Free up phone storage safely by checking that the original file exists on your home computer with matching size first (protecting favorites and choosing a date range), or remove individual and batch-selected backed-up items from your phone without affecting the computer backup.
- **iOS free trial and one-time unlock**: Desktop (macOS / Windows), Android, and the AGPL-3.0 source code are free to use and build yourself. On iOS, a 30-day base free trial starts from your first backed-up photo: when the base trial ends, only new backups and phone space cleanup pause, and you can manually enable a one-time 7-day free grace extension (if unused) or unlock with a one-time Personal or Family lifetime purchase to resume them; once the 7-day grace period also ends, resuming new backups and cleanup requires a one-time Personal or Family lifetime unlock (check your local App Store). In both read-only states, backed-up photos always remain free to view and save back to your phone ([iOS unlock FAQ](https://p-pass.hawkeye-xb.com/faq/#ios-unlock)).
- **Cross-platform background continuation**: Android backs up automatically in the background on Wi-Fi; iPhone supports overnight continuation when plugged in on Wi-Fi, and iOS 26+ keeps hand-picked transfers running in the background with progress on the Dynamic Island and lock screen.
- **External drives and full-library relocation**: Store your photo library on an external drive (safe to eject anytime when idle, with automatic pause on disconnect to protect the index), or relocate the entire library to another folder or drive from desktop without re-pairing phones.
- **Multi-language interface**: Switch between Follow System, Chinese, and English at any time on desktop and Android; iOS additionally supports German and Japanese.

## Download

| Platform | Package / Channel | Notes |
|---|---|---|
| **macOS (Apple Silicon)** | [`P-Pass_<version>_macos-arm64.dmg`](https://github.com/hawkeye-xb/P-Pass/releases/latest) | Signed with Developer ID and notarized. Drag **P-Pass** into Applications. |
| **Windows (64-bit)** | [`P-Pass_<version>_x64-setup.exe`](https://github.com/hawkeye-xb/P-Pass/releases/latest) | **Not code-signed.** SmartScreen shows "Windows protected your PC": choose **More info -> Run anyway**. See [Blocked by AV / SmartScreen](docs/troubleshooting/blocked-by-av.md). |
| **Android (8.0+)** | [`P-Pass_<version>_android.apk`](https://github.com/hawkeye-xb/P-Pass/releases/latest) | Signed APK. Allow installing from unknown sources when prompted. |
| **iPhone (iOS 16+)** | **[App Store](https://apps.apple.com/app/id6822143047)** | Outside mainland China: install directly from the App Store.<br>Mainland China: P-Pass is not listed in the mainland China App Store. Install Apple's TestFlight from the App Store, open the **[TestFlight invite](https://testflight.apple.com/join/htBATauc)** on your iPhone, tap Accept and Install, and turn on automatic updates (each TestFlight build expires 90 days after release). |

> **Which release should you download?** The Releases page also lists two rolling development tags (`dogfood` and `test-channel`). Those are for testing builds. For everyday use, download from the **[latest release](https://github.com/hawkeye-xb/P-Pass/releases/latest)**.

## Quick Start (3 Steps)

### 1. Install on your computer

1. Download the macOS `.dmg` or Windows `.exe` from the [latest release](https://github.com/hawkeye-xb/P-Pass/releases/latest) above.
2. **macOS**: open the `.dmg` and drag **P-Pass** into Applications. On first launch, right-click the app and choose **Open** if Gatekeeper prompts.
3. **Windows**: run the `.exe` installer. Because it is not code-signed yet, SmartScreen shows a warning; choose **More info -> Run anyway**, then launch **P-Pass** from the Start menu. If antivirus software blocks the file, follow [Blocked by AV / SmartScreen](docs/troubleshooting/blocked-by-av.md) to verify its hash and allow it.

### 2. Finish the setup wizard

Open **P-Pass** on your computer and step through the wizard:

1. Pick the folder on this computer where your family photos will be stored as plain original files.
2. Start the background service so the computer stays ready to receive backups.
3. Wait for the pairing QR code to appear on screen.

![P-Pass Desktop pairing QR code modal](docs/images/desktop-pair-qr.png)

### 3. Install on your phone and scan to pair

1. Install P-Pass on your iPhone or Android phone using the links in the Download table above.
2. Open P-Pass on your phone and scan the QR code shown on your computer. Your phone displays a 6-digit confirmation code; type that code on the computer and click **Allow**.
3. Choose which albums (and whether to start from today or include older photos) to back up.
   - **Android**: backups run whenever P-Pass is open. Turn on background backup from the card on the home screen to back up automatically on Wi-Fi when battery is not low.
   - **iPhone**: backups run while P-Pass is open; with **Send in the background** enabled, iOS can resume transfers overnight when plugged in on Wi-Fi, and iOS 26+ keeps hand-picked transfers running in the background with progress on the Dynamic Island and lock screen.
4. Open the app on any paired device to browse the shared family photo timeline.

<img src="docs/images/mobile-timeline.png" alt="Mobile photo timeline view" width="320" />

> **Need help?** Most first-run issues come from Windows SmartScreen or antivirus false positives; check [Blocked by AV / SmartScreen](docs/troubleshooting/blocked-by-av.md) first. For anything else, open an issue on GitHub.

---

## For Developers & AI

Every client and core library lives in this monorepo. Repository rules and contributor workflow for coding agents live in [AGENTS.md](AGENTS.md) and [CLAUDE.md](CLAUDE.md).

### Monorepo layout

```text
crates/       Rust core (Cargo workspace, 12 crates)
  proto/          Wire format: message types, JSON codec, golden snapshots
  transport/      Transport trait + iroh impl (the ONLY crate importing iroh)
  storage/        SQLite index, migrations, repositories
  core-index/     Ingest, dedup, timeline, index rebuild (pure domain logic)
  core-media/     EXIF metadata (pure parsing)
  media-codec/    HEIC/JPEG decode, thumbnails, ffmpeg frame extraction
  decode-worker/  Isolated child-process image decoder (ppf-decoder)
  pair-pake/      6-digit pairing code SPAKE2 + key confirmation
  platform/       Platform adapter trait (the ONLY crate with OS #[cfg])
  daemon/         Assembly: authz router, pairing, backup intake, queries, local IPC, local stats logging
  diag/           Diagnostic state machine, msg_key dictionary, i18n
  version-cmp/    Shared version comparison and shell/daemon relation logic
apps/         Per-platform applications (thin UI layers; core logic lives in crates)
  desktop/        Tauri desktop shell (talks to the daemon over local IPC only)
  android/        Android app (shared Rust transport core via UniFFI + generated proto types)
  ios/            iOS app (SwiftUI + shared Rust transport XCFramework via UniFFI)
infra/        Cloud & self-hosting infrastructure
  workers/        Rendezvous / update workers (Cloudflare Workers)
  relay/          Relay deployment templates (placeholders only)
  selfhost/       One-command Docker Compose for self-hosters
  review-env/     Hosted review environment config and scripts
  website/        Deployment notes for the static site
site/         Public website (Astro)
tools/        testclient (scenario CLI), arch-check, codegen scripts, release & flow gates
tests/        Cross-module failure scenarios and test vectors
docs/         Engineering docs: ROADMAP, decisions, runbooks, troubleshooting
```

### Build & caching

- **Rust**: Cargo workspace builds incrementally with a shared `target/` cache; CI caches the registry and artifacts keyed on `Cargo.lock`.
- **Binary distribution**: pushes to `main` build Linux/macOS binaries and update the rolling `dogfood` prerelease so deployment hosts can pull via `gh release download dogfood` without compiling.
- **Android / iOS**: Gradle incremental build cache for Android (`apps/android`); Xcode + generated Rust XCFramework (`tools/build-ios-transport-xcframework.sh`) for iOS (`apps/ios`).
- **Task runner**: `just` is the single entry point (`just ci` runs formatting, clippy, tests, and architecture checks).

### Development

The JDK for local Android tooling is pinned in `.java-version` at the repo root (CI reads the same file). Install it on macOS with `brew install openjdk@$(cat .java-version)`.

```bash
just ci                    # all gates (must pass before committing)
cargo nextest run          # full Rust test suite
tools/dogfood-smoke.sh     # end-to-end smoke test
```

**On Windows**: `just` recipes use POSIX shell, so `bash` must be on `PATH`. Git for Windows ships `bash`, but puts only its `cmd` directory on `PATH` by default, so plain PowerShell fails with `could not find the shell bash`. Run `just` from Git Bash, or add Git's `bin` directory to `PATH`:

```powershell
$env:PATH = "C:\Program Files\Git\bin;$env:PATH"   # current session only
```

Run `powershell -NoProfile -ExecutionPolicy Bypass -File tools\windows\env-check.ps1` to verify local setup (check the `just.shell` line).

### Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for contribution guidelines, including the required DCO sign-off on every commit. Report security vulnerabilities privately as described in [SECURITY.md](SECURITY.md).

### License

P-Pass is licensed under the **GNU Affero General Public License v3** (AGPL-3.0). See [LICENSE](LICENSE) for the full text. All crates, the Android app, the iOS app, the desktop shell, and the website (`site/`) are covered. Copyright (C) 2026 Hawkeye XB.

Official releases distributed through app stores such as Apple's App Store are covered by an additional statement from the copyright holders: see [APP_STORE_EXCEPTION.md](APP_STORE_EXCEPTION.md).

The P-Pass™ name, logos, and app icons are not covered by the AGPL-3.0 license; see [TRADEMARKS.md](TRADEMARKS.md) for usage rules.
