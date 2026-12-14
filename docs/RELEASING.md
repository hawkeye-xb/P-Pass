# RELEASING — P-Pass versioning & release norms (REL-01)

> 规范源：REL-01 卡（2026-08-04）。Trunk-based development: **main is
> always releasable**. Tag = release (SemVer). Hotfix only opens a
> `release/vX.Y` branch. Draft → human publish. Bump + changelog before
> every release.

## 1. Versioning model

- **SemVer** (`MAJOR.MINOR.PATCH[-prerelease]`) is the only version format.
  Pre-release suffixes: `-test.N` (pipeline acceptance), `-beta.N`, `-rc.N`.
- **One source of truth for the code version**: `Cargo.toml` workspace
  `version`. `tools/bump-version.sh` syncs it with Android
  `versionName`/`versionCode` — never edit them by hand separately.
- **Tag = release**. `v<version>` tags exactly the released commit.
  `v0.2.0-test.7` is a pre-release tag; `v0.2.0` is the eventual stable tag.
- **Never overwrite or move an existing tag** (user ruling 2026-08-04:
  "每个版本的问题都是独一无二的"). A failed acceptance tag stays in history
  as its own record; bump to `-test.N+1` and re-run. `bump-version.sh`
  refuses to reuse a tag that already exists.
- **UPD-13（#660，2026-10-04 起）：批次号与「每端版本号」是两条线。**
  - **批次号 = tag**，用日期形式 `vYYYY.MM.N`（年.月.当月第几版，如
    `v2026.10.1`）。⚠️ **不要**写 `v2026.10.1-2`：在 SemVer 里 `-2` 是预发布
    后缀、比 `2026.10.1` **小**，客户端的版本比较会判错。
  - **每端版本号**存在 `release/versions.json`（`desktop` / `android` /
    `androidVersionCode`）：只有该端**真的改了**才涨，另一端的文件一个字节都
    不动。`tools/bump-version.sh --platform desktop|android|both <ver>` 维护它；
    `tools/release-version.sh <platform>` 是 CI 读取它的唯一入口（正式 tag 取
    该端号；`-test.` tag 仍取 tag 名 —— 那是 test 通道判据，且连续的 test tag
    必须能互相升级）。
  - 后果：同一个 tag 下两端可以印不同的版本号（tag `v2026.10.3` 里 macOS
    0.9.1 / Android 0.9.4 是正常的）。用户报版本号时要带上平台。
- **老格式 `manifest.json` 冻结在 0.9.0**（`release/legacy-manifest.json`）：
  正式版发布时把它**原样**作为 release 资产上传，其 URL 指向 R2 上
  `releases/<tag>/…` 的**不可变副本**（mirror-latest 每次发布都会写这些副本）。
  它只服务「还装着 0.9.0 之前版本」的客户端、给它们一次性升级。**不要**把它改成
  动态清单：两端版本线分化后，动态清单的 version 会高于某端包内版本，客户端会
  陷入「提示更新 → 装上还是旧号 → 再提示」的死循环。

## 2. Branching

- **main**: always releasable. All features land via PR to main
  (branch protection: no force-push, no deletion).
- **Short-lived PR branches**: `feat/<card>` / `fix/<card>`, < 3 days.
- **`release/vX.Y`**: only for hotfixes to a shipped minor line.
  Cherry-pick the fix, tag `vX.Y.Z+1`, then merge back to main. No other
  branch types.

## 3. Release flow (normal)

1. **Bump（只涨本端）**: `tools/bump-version.sh --platform android 0.9.4`
   （两条线一起走时省略 `--platform`）。它维护真相源
   `release/versions.json`，并同步该端的文件（desktop 线 = 根 workspace +
   桌面四件套；android 线 = `build.gradle.kts` 的 versionName 回退串 +
   versionCode 单调 +1）。拒绝已打过 tag 的版本号、非递增版本，以及
   「真相源与文件不一致」（drift）。
2. **Changelog**: move `[Unreleased]` → new version section in
   `CHANGELOG.md` (keep-a-changelog format, user-visible changes only).
   **This section becomes the opening of the release body** (see step 5) —
   maintain it during commit/PR, not the night before tagging.
   Keep the platform prefixes (`Android 端：` / `macOS 端：` / `Windows 端：` /
   `桌面端：`) on entries that concern one platform — they are the input for
   step 2b. **CHANGELOG no longer feeds the in-app update dialog** (`#741`;
   the old per-platform filtering `#737` / `#743` was removed).
   **Baseline = actually published formal Releases (`#1636`)**: if an
   intermediate formal tag has a Draft Release that was never published, its
   `CHANGELOG.md` entries must have an explicit disposition before the next
   release — either merge them into the next formal section and remove the
   draft header, or keep the header with only an explicit note (such as
   `本版本未发布，内容已并入 [x.y.z]。`) and no remaining change subsections
   or list items (`tools/release/changelog-section.sh --check` enforces this
   in `ci-docs` and `release.yml`).
2b. **User update notes (`#741`)**: for every platform whose version went up,
   write `release/notes/<platform>/<version>.zh.txt` + `.en.txt` (plain text,
   one item per line, ≤ 3 items / ≤ 200 chars each language). The release
   pipeline copies them verbatim into that platform's manifest (`notes` = zh
   for old clients, `notes_i18n` = {zh, en}); no file ⇒ empty notes ⇒ the
   client shows its default text. An agent drafts them **only from merged PR
   titles and CHANGELOG entries of that platform**, submits them as a PR, and
   they count only after the reviewer approves and merges. Rules, CI lint and
   drafting flow: [`docs/release-notes-rules.md`](release-notes-rules.md).
   A formal tag whose platform version went up without a notes file gets a
   `::warning::` in `create-draft` (not blocking).
2c. **Doc sync**: verify that user-visible features added in this release are
   synced to `README.md`, `README.zh.md`, and `site/src/pages/llms.txt.ts`
   (`What it does` and related sections) so users, search engines, and AI
   agents do not see an outdated capability list.
3. **PR** → merge to main (main must be green: PR Checks).
4. **Release (#1349 — the only entry)**: run the Release workflow by hand
   (Actions → Release → Run workflow, `tag` = the new tag name, `release` = true, on `main`;
   for test builds `just release-test <platforms>` does exactly this). **Do not push a `v*`
   tag — pushing one no longer triggers anything.** The workflow first runs the entry guard
   (tag name shape, on `main`, tag does not exist yet) and the full pre-release verification;
   only when all of it is green does `create-draft` create the tag (on the verified commit)
   and the draft Release with platform assets. A red verification leaves no tag behind.
   > **Acceptance gate (#1486)**: a formal release requires an issue titled exactly
   > `[验收] <formal tag>` (e.g. `[验收] v2026.11.2`). `just release-scope --ledger <n> --pkg <test tag>`
   > only reads and writes an existing issue; it does not create one. Create that issue by hand with
   > the exact title, then run the command with its number (the first test build fills the ledger).
   > Its baseline (`last_formal`) counts only **actually published formal Releases** (excluding Drafts
   > and Prereleases, `#1636`); if an existing ledger's `since=` differs from the latest published
   > formal Release, `release-scope` warns on stderr without overwriting `since=`.
   > `plan-builds` finds it by title and runs `tools/flow/release-acceptance.sh <n> <commit>`; missing
   > ledger, duplicate ledgers, or any item not yet accepted ⇒ red before anything is built. To clear
   > an item, check it off first; an exemption also needs `结论：免验，理由…` at the end of the line.
   > A reason without the checkbox still fails the gate. After the boxes are checked, re-run the same
   > tag. An exempted item whose files change again after the accepted package stays pending re-check:
   > cut a test build that includes those changes and update the ledger first. Test tags are not checked.
   > **UPD-13 门禁**：`create-draft` 第一步跑 `tools/check-version-bump.sh` ——
   > 改了 `crates/**` / `apps/desktop/**` / `assets/**` / `Cargo.*` 却没涨
   > `desktop` 号，或改了 `apps/android/**` 却没涨 `android` 号，**直接红**
   > （漏判门禁，只对正式 tag 生效；test tag 的版本号就是 tag 名；基线取上一个已 Publish 正式 Release，
   > 由 `tools/release/prev-published-tag.sh` 判定，#1636）。
   > **Build once, promote (`#838`)**: on a formal tag, `plan-builds`
   > (`tools/release/plan-builds.sh`) compares each platform's version in
   > `release/versions.json` with that platform's manifest in the Latest formal
   > release. Same version ⇒ that platform is **not rebuilt**: `android-reuse` /
   > `macos-reuse` / `windows-reuse` copy Latest's installers into this release after checking the
   > bytes against Latest's own record (manifest sha256 / `SHA256SUMS-macos-arm64` /
   > `SHA256SUMS-windows-x64` + `manifest-windows.json`) and the version the installer reports (APK
   > `versionName`, `Info.plist` `CFBundleShortVersionString`, the setup.exe PE `FileVersion`);
   > either check failing turns the run red. Windows uses the desktop version
   > (`versions.json.desktop`, shared with macOS); a Latest without Windows assets
   > (the first formal Windows release) ⇒ Windows builds (#788). The
   > release body says which platform was reused and from which tag. Anything
   > uncertain (no Latest, missing manifest or installer, re-run of the Latest
   > tag itself) ⇒ build. Every platform reused and iOS skipped ⇒ `plan-builds` fails and no
   > draft is created. Test tags never reuse; they build per platform by changed
   > paths (see §3.6). If artifact-shaping build
   > scripts changed for a reused platform, `plan-builds` warns: the change ships
   > only with that platform's next version bump.
5. **Human publish**: review the existing draft created by the workflow, then
   publish **that draft** from the GitHub web UI (Releases → the draft →
   Publish release).
   > **Immutable releases safeguard (`#1662`)**: this repository enables GitHub
   > **immutable releases**. **Only publish the existing draft** — never click
   > "Draft a new release" or open `/releases/edit/<tag>` to create a second
   > release with the same tag. Publishing a newly created empty release
   > permanently locks the tag name so assets can never be added and the tag
   > must be abandoned (2026-11-11 incident: `v2026.11.2` was burned and
   > re-released as `v2026.11.3`). Before publishing, verify with
   > `gh release view <tag> --json assets,isDraft,author` that `isDraft` is
   > `true`, `author` is `github-actions[bot]`, and all expected platform assets
   > are attached; right after publishing, verify
   > `releases/latest/download/manifest-*.json` does not return 404.
   Three checks:
   - **the body must open with this version's user-visible changelog**;
     signing status / SHA-256 / asset list belong in later sections (§3.5).
     Since `#773` the workflow does this itself: on a formal tag the draft
     body opens with `## 本版更新（<batch>）` + the CHANGELOG `[<batch>]` section
     in full (`tools/release/changelog-section.sh`), the build ledger follows;
     test tags are unchanged. If CHANGELOG has no such section the step only
     warns — check the body opens with it before publishing
   - the signing status + asset list + E2E live scenarios result (if the
     tag ran one) are consistent with the commit you tagged
   - user-visible features added in this release are synced to `README.md` / `README.zh.md` / `site/src/pages/llms.txt.ts`
   > Local `gh` is used by `just start`, `just done`, `just triage`, and `just release-scope`.
   > `gh` inside `.github/workflows/` runs on the runner with `GITHUB_TOKEN`.

## 3.5 Update channel (UPD-01) — current scope & known gaps

- Every release emits **`manifest.json`** as a release asset
  (`tools/make-update-manifest.mjs`; tauri-plugin-updater style, sha256
  per platform + Ed25519 signature gated on `UPDATE_SIGNING_KEY`).
- **UPD-13（#660）起，正式版同时产出分端清单** `manifest-android.json` /
  `manifest-macos.json`（顶层 `version` = **该端自己的**版本号，只含该端条目）：
  两端客户端各读自己那份（R2 优先、GitHub 兜底），所以「只有一端变更」的版本
  不会去打扰另一端。老格式 `manifest.json` 只服务旧客户端（已冻结，见 §1）；
  test tag 不走冻结件，`manifest.json` 仍是 tag 版本的动态清单（test-channel 指针）。
  Clients resolve it through an **ordered candidate list** (UPD-12/`#650`):
  1. `https://p-pass-dl.hawkeye-xb.com/manifest.json` — the R2 mirror. The
     mirror workflow rebases the android entry to the mirror's own download
     path, so mainland devices never touch GitHub for check *or* download.
  2. `releases/latest/download/manifest.json` — GitHub, kept as the fallback
     (every already-installed client points here).
  A source is skipped only when it answers 404 (that source has nothing) or
  fails; the first source returning a parseable manifest decides. Both URLs
  are pinned by `UpdateCheckerTest` — changing order or URLs requires touching
  that test.
  **R2 carries stable only (UPD-18 `#706`)**: `mirror-latest.yml` never
  mirrors a `-test.` tag, whatever triggered it (dispatch included), and
  judges "newest" among non-test releases only. Test builds reach devices
  solely through the GitHub `test-channel` pointer. The decision lives in
  `tools/mirror-resolve-tag.sh` and is tested by
  `tools/test-mirror-resolve-tag.sh` (CI Docs lane).
- **`notes` / `notes_i18n` are the hand-written user notes (`#741`)**, not the
  release body: `release/notes/<platform>/<version>.<zh|en>.txt`, copied
  verbatim by `make-update-manifest.mjs --notes-dir release/notes` (§3 step 2b,
  rules in [`docs/release-notes-rules.md`](release-notes-rules.md)). The Android
  dialog picks the app's language, rejects text containing links / emails /
  phone-like numbers / bidi or zero-width characters, and otherwise falls back
  to its default text. The release body still **opens with the version's
  user-visible changelog** (REL-08/`#626`) for people reading the Release page;
  signing status, SHA-256 sums and asset lists belong in later sections.
  Every path that produces a manifest uses the same source (`#740`): the manual
  `repair-manifests.yml` also composes with `--notes-dir release/notes`, taking
  `release/` (versions, notes, frozen legacy manifest) from the tag it repairs,
  so a repaired manifest carries the same notes the release run produced. No
  workflow feeds the release body into `notes`; `tools/release-notes.test.mjs`
  scans all workflows and fails if one does.
- **404 semantics**: while the latest release is a *draft* (or none
  exists), that URL 404s — clients must treat it as "no update",
  **silently** (no error banner; a test tag you forgot to publish must
  never alarm users).
- **Manifest scope**: each platform a release builds writes its own manifest.
  Android reads `manifest-android.json`; the desktop shell updates in-app
  through tauri-plugin-updater — macOS from `manifest-macos.json` (the
  `.app.tar.gz` with `lib/` embedded), Windows from `manifest-windows.json`
  (NSIS, written by `finalize-manifest-windows`). Since #788 (2026-10-26)
  formal tags build or reuse Windows too (unsigned, see #788), so Windows
  updates exist on both channels. Test and stable use the same mechanism; only the
  manifest URL differs, written into the plugin config at build time
  (`tools/release/tauri-config.mjs`, #852). The R2 mirror carries the
  Android, macOS and (since #788) Windows stable manifests. The legacy `manifest.json` carries no
  desktop entry.
- Signing: `UPDATE_SIGNING_KEY` (tauri signer, minisign hashed format).
  Without it the manifest ships with empty signatures and the release
  notes say "unsigned".

## 3.6 Update channels (REL-02) — test / stable

Two channels, **stable is always the default** (family devices are never
touched by test builds). No client has a channel switch: the channel is
fixed at build time — desktop via the updater endpoint written into the
plugin config (#852), Android via `channelFromVersion()` on the injected
version string (`-test.` ⇒ test):

- **stable** (family devices): clients keep hitting GitHub
  `releases/latest/download/manifest.json` directly — URL and semantics
  unchanged (locked by a unit test; do not touch). GitHub `latest` only
  ever points at a *published* release, so **publishing manually IS the
  release action** after acceptance.
- **test** (dev/dogfood devices): a tag containing `-test.` keeps its own
  release as a **draft** — a private build record only; nothing reads it, and
  deleting it breaks nothing (#872). Devices are served from `test-channel`.
  **Per-platform test builds (#852):** a test tag builds only the platforms
  whose inputs changed since the version that platform's test-channel
  manifest points at (`tools/release/plan-builds.sh`): `apps/android/` →
  Android; `apps/desktop/` → macOS + Windows; macOS packaging scripts →
  macOS; `tauri.windows.conf.json` → Windows; docs, `.coderabbit.yaml`,
  `.github/ISSUE_TEMPLATE/` → none; Rust
  (`crates/`, `tools/testclient/`, root `Cargo.toml` / `Cargo.lock`) → by the
  Cargo dependency graph (#1062, `tools/release/rust-impact.py`): a changed
  workspace crate triggers only the platforms whose entry package depends on
  it (Android and iOS `transport[mobile-ffi]`, macOS
  `daemon` + desktop shell, Windows `daemon` + `testclient` + desktop shell),
  so `crates/daemon` → macOS + Windows and `crates/transport` → all four; a
  root `Cargo.toml` change that only bumps `[workspace.package].version` →
  macOS + Windows; `Cargo.lock` → the platforms that reach the changed
  external packages; anything Rust it cannot resolve → all. Everything else
  (`assets/` incl. `assets/i18n/`, `tools/`, `.github/` except issue
  templates, `release/`, `rust-toolchain.toml`, …) or anything uncertain → all. An
  unchanged platform is not built and its test-channel manifest is left as
  is. Nothing changed anywhere ⇒ `plan-builds` fails, no draft.
  **Rebuilding one platform of a test tag:** dispatching `release.yml` with
  `tag` = an existing test tag and `platforms` = e.g. `macos` re-runs only
  that platform and re-points its test-channel manifest — but only when
  `plan-builds` still says `build` for it (it does when test-channel already
  points that platform at this tag, i.e. a re-run). Dispatch cannot force a
  platform that `plan-builds` skips (Windows is the exception: a dispatch
  naming it always builds it), and it cannot replace a release: the tag
  must exist first (the rebuild mode is `release` = false), and a release (`release` = true)
  already runs the per-platform plan.
  **Test channel (REL-07 / #872):** `test-channel` is a fixed, rolling
  prerelease (created on the first test release, never latest; do not
  delete it) holding both the per-platform manifests (`manifest-android.json`,
  `manifest-macos.json`, `manifest-windows.json`, plus the legacy
  `manifest.json` for older Android test builds) and the installers they
  point at. For each platform it built, `tools/release/point-test-channel.sh`
  (1) uploads the installers (plus the macOS dmg for manual installs),
  (2) refuses unless every download URL in the manifest is already in
  `test-channel`, (3) overwrites that platform's manifest. It never deletes:
  the per-platform jobs run in parallel and each only owns its own manifest
  and installers. After all of them finish, the single `cleanup-test-channel`
  job runs `tools/release/cleanup-test-channel.sh` once, serially and
  idempotently: it deletes installers whose version no manifest points at,
  and test drafts (and their tags) older than the newest version any manifest
  points at and not pointed at themselves; the current run's own tag is never
  deleted (a re-run of an older tag must not lose its release). So `test-channel` always
  holds exactly the current package per platform, and the Releases page
  carries no `-test.N`. Re-running an older tag's workflow never moves a
  pointer backwards. A cleanup failure is a warning, not a failed release:
  the assets are uploaded and the manifests already point at them, so clients
  can download; only disk usage is affected. A failed upload/point still
  fails the run, and the cleanup job is skipped then, so it cannot mask that
  failure. Nothing calls the GitHub
  API at client time, so there is no anonymous rate limit and no `GH_TOKEN`
  to manage on devices.
  **Overlapping Release runs (#1556):** test releases are serialized at the
  workflow level — every tag containing `-test.` shares the fixed concurrency
  group `test-channel` with `cancel-in-progress: false`, so a later test run
  queues until the previous one (including its cleanup) finishes; a stable
  release uses a different group (`release-stable-<tag>`) and is not blocked by
  test releases.
  Each client reads its own manifest: Android
  `test-channel/manifest-android.json`; the desktop shell's updater plugin
  `test-channel/manifest-<platform>.json` (endpoint baked at build time by
  `tools/release/tauri-config.mjs` when the version contains `-test.`).
  Clients read GitHub directly; the former Cloudflare update Worker was
  retired with #860.
- **Tags stay**: the tag triggers the build and is each platform's
  per-platform baseline (`plan-builds.sh`); keep the tags the test-channel
  manifests point at.
- Desktop note: since #852 a desktop test build updates in-app exactly
  like stable (updater plugin: check → download → verify → replace →
  restart); only the endpoint differs. Test builds from before #852 still
  open the download page and need one manual install to cross over.

## 3.7 Desktop auto-update regression (UPD-06/07, 2026-10-03)

**Bootstrap property**: an update fix is only exercised by the *next* hop — `N → N+1` runs N's
code. So ship two builds: the **fix carrier** (all changes) and a **stub carrier** (bump-only,
its sole purpose is to offer an update). The starting version is installed **manually** from the dmg.

Publish order matters: publish the start version **first** (while the target is still a draft,
`releases/latest/download/manifest.json` 404s and clients correctly answer "no update"), then publish the target.

1. Publish the start version → install its dmg into `/Applications` → quit fully and reopen →
   `defaults read /Applications/P-Pass.app/Contents/Info.plist CFBundleShortVersionString` = start version
2. **Log out and back in (or reboot)** — so launchd owns the shell. Without this, `kickstart -k`
   has nothing to kill and you only exercise the fallback path.
3. Publish the target version.
4. In the app: Check for updates → progress → install → the app restarts itself.
5. **Pass** = Info.plist shows the target version, footer/settings show shell == service (no
   mismatch), and a second check answers "up to date". **Allowed degradation** = falling back to
   the in-process relaunch (the `#616:` log line says why) — record which path ran.
   **Blocking** = a manual Cmd+Q is required, the version stays old, or a mismatched state never clears.

## 4. Release flow (pipeline acceptance / test tags)

- Acceptance tags: `v<X.Y.Z>-test.N` (increment N, never reuse).
- They exercise the full Release workflow against a draft; publish
  only when the acceptance passes and the version is intended for users.

## 4.1 CI split by domain (CI-01, 2026-08-12)

The old `pr.yml` (every push ran all four jobs) is replaced by per-domain
workflows, each gated on its own `paths` (pure docs/cards commits → zero CI):

- `ci-rust.yml` — `crates/** Cargo.* config/** assets/i18n/** tools/arch-check.sh`
  → lint + test + arch-check + deny. Scenarios (T-070) moved to e2e.yml's
  nightly + tag gate.
- `ci-android.yml` — `apps/android/** assets/i18n/**` → unit tests + APK.
- `ci-desktop.yml` — `apps/desktop/** assets/**` → src-tauri lib tests + vite build.
- The five lanes (`ci-rust` / `ci-desktop` / `ci-android` / `ci-ios` / `ci-docs`)
  have a `concurrency` group; the other workflows (`ci-identity`, `ci-dco`,
  `ci-secrets`, `ci-review`, `e2e`, `release`, `repair-manifests`) do not. Since #1468 the
  five lanes put the event name in the group and set `cancel-in-progress` to
  false for `push` to main (a running full run is never cancelled; only the
  newest queued one is kept); other events still cancel older runs.
  Exception: a manual `ci-ios` dispatch with `testflight_version` set also
  leaves the running TestFlight upload alone (`cancel-in-progress` is
  `github.event_name != 'push' && inputs.testflight_version == ''`), so the new
  run queues behind it. `tools/test-ci-lane-invariants.sh` guards this.
- `release.yml` gained a `platforms` dispatch input (`android`/`macos`/
  `windows` comma list; empty = all). Tag pushes build per platform:
  formal tags by version bump (#838; Windows included since #788),
  test tags by changed paths (#852).
- R2 mirror: **removed 2026-08-25**. Assets are served from GitHub
  release downloads only; the update manifest always points there.
  Re-enabling it requires fixing the coupling first (see `REL-04`).

## 4.2 iOS / TestFlight (#348)

- iOS ships through TestFlight only (no sideload / self-update). The `ios` job in `release.yml` archives,
  signs with App Store Connect **cloud-managed signing** (API key `ASC_KEY_ID` / `ASC_ISSUER_ID` / `ASC_KEY_P8`
  in GitHub Secrets, App Manager role; no p12 anywhere) and uploads. Missing secrets => the job skips cleanly and the
  release notes say so.
- Version line: `release/versions.json` has an `ios` entry (formal tags); test tags use the tag name, same as the
  other ends. Bump with `tools/bump-version.sh --platform ios <ver>` (also updates `PPASS_FALLBACK_VERSION`).
  Build number (`CFBundleVersion`) is derived by `tools/ios/stamp-version.sh`; the same full version always yields the
  same number, and App Store Connect rejects a duplicate (re-running an uploaded tag is a no-op: the script checks ASC first).
- "Only build what changed": `plan-builds.sh` decides `ios=build|skip` (never reuse: TestFlight cannot take the same build
  twice). Test tags compare against `test-channel/manifest-ios.json` (written after a successful upload); formal tags
  compare `versions.json.ios` with the previous formal tag. iOS inputs (apps/ios, tools/build-ios-*, crates/transport,
  Android `strings.xml`, ...) changed without an `ios` bump => `check-version-bump.sh` fails the formal tag.
- Manual run without a tag (any branch): `gh workflow run ci-ios.yml --ref <branch> -f testflight_version=vX.Y.Z-test.N`
  (must be a test/beta version; bump N on every retry). Local: `PPF_BUILD_VERSION=... tools/ios/testflight-upload.sh --archive-only`.
- Signing happens only at export: the archive is built with `CODE_SIGNING_ALLOWED=NO` (no certificate, no Apple calls),
  then ad-hoc signed to carry the entitlements; `-exportArchive` uses cloud signing with the API key. CI never creates
  certificates (gate: `tools/ios/check-testflight-signing.sh`). Read-only certificate list:
  `gh workflow run ci-ios.yml --ref <branch> -f list_certificates=true`.
- `ITSAppUsesNonExemptEncryption=NO` in Info.plist: the app only uses standard transport encryption (TLS/QUIC), which is exempt.
- Environment setup for a new machine: [ios-dev-setup.md](ios-dev-setup.md).

## 4.3 Supply-chain guarantees (#1151)

- Provenance: a dedicated `attest` job generates SLSA build provenance for every asset the run built
  (macOS dmg / `.app.tar.gz`, Windows installer + `daemon.exe` / `testclient.exe`, Android APK). Build jobs hold no
  `id-token` / `attestations` permission. Verify: `gh attestation verify <file> -R hawkeye-xb/P-Pass`.
  Reused assets (`android-reuse` / `macos-reuse` / `windows-reuse`) are not re-attested; their provenance is that of the release they came from.
- Signing credentials (Apple p12, Android keystore) exist only in their signing step. macOS: `tools/bundle-desktop-macos.sh`
  runs in two phases (`PPF_BUNDLE_PHASE=build` installs dependencies with no credentials; `sign` runs after the keychain exists).
  Android: gradle produces the unsigned APK, a separate step runs `zipalign -c` + `apksigner`.
  Gate: `python3 tools/release/test-secret-isolation.py --self-test` (ci-docs lane).
- Reuse and `repair-manifests.yml` never re-sign published bytes: they carry the original update signature from the
  published manifest and verify it against the channel public key (`tools/release/carry-signature.sh`). No valid signature
  found => the job fails; cut a new tag instead.
- Download limits: the desktop shell (`crates/platform/src/update_limits.rs`, used by `update_install.rs`) and Android
  (`UpdateChecker.kt`) cap the update manifest (30 s) and the installer (256 MiB, 60 min total; Android also caps the
  manifest at 1 MiB). Going over aborts the download. The desktop manifest is read inside the updater plugin, so it is
  bounded by time only.

## 5. Version-overwrite guards (remember)

- `git tag -l "v<ver>"` exists → that version number is **taken**.
  Bump higher or use a pre-release suffix.
- Old tags are never deleted or moved (even "by mistake" — a moved tag
  breaks reproducibility of the shipped artifact).
- `CHANGELOG.md` sections are append-only: past releases are never
  rewritten after publish.

---

# RELEASING — 版本与发布规范（中文版）

> Trunk-based 流程成文：main 永远可发布；tag = release（SemVer）；
> hotfix 才开 `release/vX.Y` 分支；draft → 人工 publish；每 release 前
> bump + changelog。

## 1. 版本模型

- 只有 SemVer（`MAJOR.MINOR.PATCH[-预发布]`）。预发布后缀：
  `-test.N`（流水线验收）、`-beta.N`、`-rc.N`。
- **代码版本唯一事实来源**：`Cargo.toml` workspace `version`。
  `tools/bump-version.sh` 一次同步 Android `versionName`/`versionCode`，
  不要手工分开改。
- **tag = release**。`v<version>` 精确打在发布 commit 上。
  `v0.2.0-test.7` 是预发布 tag，`v0.2.0` 才是最终稳定 tag。
- **绝不覆盖/挪动已有 tag**（2026-08-04 用户裁决："每个版本的问题都是
  独一无二的"）。验收失败的 tag 留在历史当独立记录，bump 到
  `-test.N+1` 重跑。`bump-version.sh` 拒绝复用已存在的 tag。

## 2. 分支

- **main**：永远可发布。功能一律 PR 合入（分支保护：禁 force-push、禁删除）。
- **短命 PR 分支**：`feat/<卡>` / `fix/<卡>`，< 3 天。
- **`release/vX.Y`**：只给已发布小版本的 hotfix。cherry-pick 修复 →
  打 `vX.Y.Z+1` → 合并回 main。没有其他分支类型。

## 3. 发布流程（常规）

1. **bump**：`tools/bump-version.sh <新版本>`——一次改 Cargo.toml +
   Android 版本（versionCode 单调 +1）。拒绝已打过 tag 的版本号和
   不递增的版本号。
2. **changelog**：`CHANGELOG.md` 里 `[Unreleased]` 段挪成新版本段
   （keep-a-changelog 格式，只记用户可见变更）。**这一段就是 release 正文的开头**
   （见第 5 步）——在 commit/PR 阶段就维护它，别等打 tag 前一晚才补。
   只涉及一端的条目继续以「Android 端：」「macOS 端：」「Windows 端：」「桌面端：」
   开头——它们是 2b 起草说明的输入。**CHANGELOG 不再进入应用内更新弹窗**（#741；
   原 #737 / #743 的按端过滤推导已删除）。
   **以真正 Publish 过的正式版为基准（#1636）**：中间产生的草稿 Release 若最终未发布，
   它在 `CHANGELOG.md` 里的条目必须去向明确——并入下一个正式版本段并删去草稿标题，
   或保留标题但只写「本版本未发布，内容已并入 [x.y.z]。 / 本版本未发布」等明确说明、
   不得滞留 `### Added/Changed/Fixed` 或条目列表（由 `tools/release/changelog-section.sh --check`
   在 `ci-docs` 与 `release.yml` 预检把关）。
2b. **用户更新说明**（#741）：本次版本号涨了的每一端，写
   `release/notes/<platform>/<version>.zh.txt` 与 `.en.txt`（纯文本、每行一条、
   每种语言 ≤ 3 条 / ≤ 200 字）。发版流水线把它们原样放进该端清单（`notes` = 中文，
   给旧客户端；`notes_i18n` = {zh, en}）；没有文件 ⇒ 说明为空 ⇒ 客户端显示默认文案。
   agent 起草，输入**只限本端已合入 PR 的标题与 CHANGELOG 条目**，草稿以 PR 提交，
   验收人审过合入才算数。规则、CI lint 与起草流程见
   [`docs/release-notes-rules.md`](release-notes-rules.md)。正式 tag 某端版本号涨了
   却没有说明文件 ⇒ `create-draft` 告警（不阻断）。
2c. **文档同步**：确认本版新增的用户可见功能已同步进 `README.md`、`README.zh.md` 的功能说明以及官网 `site/src/pages/llms.txt.ts`（`What it does` 等段落），避免外部用户与搜索引擎/AI 读取到过时能力清单。
3. **PR** → 合入 main（main 必须绿：PR Checks）。
4. **发版（#1349，唯一入口）**：手动触发 Release workflow（Actions → Release → Run workflow，
   `tag` 填新 tag 名，`release` 勾上，在 `main` 上触发；test 版用 `just release-test <端...>`，
   它做的就是这件事）。**不要手动推 `v*` tag——推了也不会触发任何东西。** 流程先过入口守卫
   （tag 名形状、在 main 上、tag 尚不存在）与发版前验证（桌面壳只跑 Windows；Linux 桌面检查
   已随 #1555 永久移除）；全绿之后 `create-draft` 才在被验证的
   提交上建 tag 与 draft Release（三平台资产）。验证红了不会留下 tag。
   **发版期间不需要冻结合入**：验证与构建都锚定触发时的提交（`BUILD_REF`），触发后 main 继续合入
   不改变本次构建的字节；要包含更新的代码，重新触发一次即可。
   > **发版闸（#1486）**：正式版发版前必须已有标题恰为「[验收] <正式 tag>」的台账 issue（如「[验收] v2026.11.2」）。
   > `just release-scope --ledger <号> --pkg <test 包 tag>` 只读写已有 issue，不会新建：先手动建一张标题恰好是
   > 「[验收] <正式 tag>」的 issue，再用它的号跑这条命令（出第一个 test 包时写入清单；起点按**已 Publish 的正式 Release**
   > 算，跳过 Draft 与 Prerelease；若已有台账的 `since=` 与最新已发布正式版不一致只告警不自动改写，#1636）。`plan-builds` 按标题找到它，
   > 调 `tools/flow/release-acceptance.sh <台账号> <本次构建提交>`：没有台账、同名多张、有一项没清零，都在构建之前红，
   > 不上传 TestFlight、不建 tag 与草稿。修好必须先把该项勾上，免验再在行尾写「结论：免验，理由…」；
   > 只写理由不勾，门禁照样红。勾上后用同一个 tag 号重跑。
   > 免验的项在验过的包之后相关文件又改过，仍判待重验，要先出含这些改动的 test 包并更新台账。test tag 不查。
   > **构建一次、到处复用（#838）**：正式 tag 上，`plan-builds`
   > （`tools/release/plan-builds.sh`）拿每一端在 `release/versions.json` 的版本号，
   > 和 Latest 正式版该端清单的 version 比。号没变 ⇒ 该端**不重新构建**，
   > `android-reuse` / `macos-reuse` / `windows-reuse` 把 Latest 的安装包复制进本次 release，复制前核对两件事：
   > 字节与 Latest 的记录一致（清单 sha256 / `SHA256SUMS-macos-arm64` / `SHA256SUMS-windows-x64` +
   > `manifest-windows.json`），包内版本号（APK `versionName`、`Info.plist` `CFBundleShortVersionString`、
   > setup.exe 的 PE `FileVersion`）等于本次该端版本号；任一不符即红。Windows 的版本号就是
   > `versions.json.desktop`（与 macOS 共用）；Latest 里还没有 Windows（第一次正式发 Windows）⇒ 构建（#788）。
   > 正文写明哪一端复用自哪个 tag。拿不准（没有 Latest、缺清单或安装包、
   > 补跑的就是 Latest 本身）一律构建；各端都复用且 iOS 不构建 ⇒ `plan-builds` 报错、不建草稿；
   > test tag 从不复用，按改动路径逐端判定是否构建（见 §3.6）。被复用的一端若改过会影响产物的构建脚本，`plan-builds` 告警：
   > 这些改动要等该端下次涨号才进安装包。
5. **人工 publish**：核对流水线生成的已有 draft，然后在 GitHub 网页上发布**那条草稿**
   （Releases → 该 draft → Publish release）。
   > **immutable releases 防呆（#1662）**：本仓库已启用 GitHub **immutable releases**。
   > **只能发布已有的草稿**，绝不能点「Draft a new release」或用 `/releases/edit/<tag>`
   > 新建同名 release——新建并发布后 tag 会被永久锁死、资产无法补传，该版本号只能作废
   > （2026-11-11 事故：`v2026.11.2` 因此作废，改号 `v2026.11.3` 重发）。发布前先跑
   > `gh release view <tag> --json assets,isDraft,author`，确认 `isDraft` 为 `true`、
   > `author` 为 `github-actions[bot]` 且平台资产齐全；发布后立刻核对
   > `releases/latest/download/manifest-*.json` 不返回 404。
   三项核对：
   - **正文必须以本版本的用户可见 changelog 开头**；签名状态 / SHA-256 / 资产清单
     放后面的段落。#773 起由流水线自动完成：正式 tag 的草稿正文以
     `## 本版更新（<批次号>）` + CHANGELOG `[<批次号>]` 小节全文开头
     （`tools/release/changelog-section.sh`），构建台账在后；test tag 不变。
     CHANGELOG 缺这一节时只告警——发布前看一眼正文开头
   - 签名状态 + 资产清单 + e2e 结果（若本次 tag 跑了）与你打的那个 commit 一致
   - 本版新增的用户可见功能已同步进 `README.md` / `README.zh.md` / `site/src/pages/llms.txt.ts`
   > 更新清单的说明**不取自 release 正文**（UPD-03 #580 起），#741 起取自第 2b 步的
   > 手写说明文件；正文仍以用户可见 changelog 开头，是给在网页上看 Release 的人读的。
   > 所有生成清单的路径同一口径（#740）：手动补跑的 `repair-manifests.yml` 同样用
   > `--notes-dir release/notes`，且 `release/`（版本号、说明、冻结件）取自被修复的 tag，
   > 修出来的清单与当次发布产出的说明一致。没有任何 workflow 把 release 正文写进 `notes`，
   > `tools/release-notes.test.mjs` 扫全部 workflow 把关。
   > 本机 `gh` 用于 `just start`、`just done`、`just triage`、`just release-scope`。
   > `.github/workflows/` 里的 `gh` 跑在 runner 上，用 `GITHUB_TOKEN`。

## 3.5 更新清单（UPD-01）— 范围

- 分端清单（UPD-13 #660）：一次发版构建了哪一端，就产出哪一端的清单
  （`manifest-android.json` / `manifest-macos.json` / `manifest-windows.json`），
  顶层 `version` 是该端自己的版本号，只含该端条目；老格式 `manifest.json`
  只服务旧 Android 客户端（已冻结，见 §1），不含桌面条目。
- 桌面壳经 tauri-plugin-updater 应用内更新：macOS 产物是内嵌 `lib/` 的
  `.app.tar.gz`，Windows 是 NSIS（清单由 `finalize-manifest-windows` 出）。
  #788（2026-10-26）起正式 tag 同样构建 / 复用 Windows（未签名发布），两个通道
  都有 Windows 更新。test 与 stable 同一套机制，只有清单地址不同，地址在
  构建期写进插件配置（`tools/release/tauri-config.mjs`，#852），桌面设置页不
  区分通道。
- Android、macOS 与 Windows（#788）的正式版清单有 R2 镜像（UPD-12 #650 有序候选列表：R2 优先、
  GitHub 兜底；R2 只镜像正式版，UPD-18 #706）。某个来源回 404 或失败才跳过；
  最新版仍是 draft 时 404，一律静默当作「没有更新」。
- `notes` / `notes_i18n` 取自手写说明 `release/notes/<端>/<版本>.<zh|en>.txt`
  （#741），不取 Release 正文。
- 签名：`UPDATE_SIGNING_KEY`（tauri signer，minisign 格式）；缺失时清单签名为空，
  发版说明标注 unsigned。

## 3.6 更新通道（REL-02）— test / stable

两条通道，**默认永远 stable**（家人设备绝不被 test 构建波及）。桌面的
各端都没有通道切换，通道在构建期定死：桌面靠写进插件配置的清单地址（#852），
Android 靠 `channelFromVersion()` 读注入的版本串（含 `-test.` 即 test）：

- **stable**（家人设备）：客户端按**有序候选列表**解析（UPD-12 #650）——
  ① R2 镜像 `https://p-pass-dl.hawkeye-xb.com/manifest.json`（镜像侧已把
  android 条目的下载 URL 改写成本域直链，国内设备**检查与下载都不走
  GitHub**）② GitHub `releases/latest/download/manifest.json`（兜底；
  老客户端一直打的就是它）。只有 404（该源没有）或失败才落到下一项，
  **第一个能解析出 manifest 的源说了算**；两个 URL 与顺序都由
  `UpdateCheckerTest` 锁死，改它必须同时改测试。
  GitHub latest 只认已发布的正式 release，**人工 publish 就是验收后的发布动作**。
  **R2 只承载 stable**（UPD-18 #706）：`mirror-latest.yml` 不镜像任何
  `-test.` tag（含手动 dispatch），「最新」也只在非 test 的 release 里比。
  test 构建只经 GitHub `test-channel` 指针到达设备。判定在
  `tools/mirror-resolve-tag.sh`，测试是 `tools/test-mirror-resolve-tag.sh`（CI Docs lane）。
- **test**（开发/狗粮设备）：含 `-test.` 的 tag 自己的 release 一直是 **draft**——只当
  不公开的构建记录，没有任何东西读它，删了也不影响（#872）。设备一律从 `test-channel` 取。
  **test 按端构建（#852）**：test tag 只构建自「该端 test-channel 清单所指版本」以来
  输入有改动的那几端（`tools/release/plan-builds.sh`）：`apps/android/` → Android；
  `apps/desktop/` → macOS + Windows；macOS 打包脚本 → macOS；`tauri.windows.conf.json`
  → Windows；文档、`.coderabbit.yaml`、`.github/ISSUE_TEMPLATE/` → 都不算；Rust（`crates/`、`tools/testclient/`、根 `Cargo.toml` /
  `Cargo.lock`）→ 按 Cargo 依赖图归属（#1062，`tools/release/rust-impact.py`）：改动的
  workspace crate 只触发入口包依赖它的端（Android 与 iOS
  `transport[mobile-ffi]`、macOS `daemon` + 桌面壳、Windows `daemon` + `testclient` + 桌面壳），
  所以 `crates/daemon` → macOS + Windows，`crates/transport` → 四端；根 `Cargo.toml` 只涨
  `[workspace.package].version` → macOS + Windows；`Cargo.lock` → 能走到变动外部包的端；
  判定不了的 Rust 改动 → 所有端。其余（`assets/` 含 `assets/i18n/`、`tools/`、`.github/`
  （issue 模板除外）、`release/`、`rust-toolchain.toml` …）或拿不准 → 所有端。
  没改动的一端不构建，它在 test-channel 里的清单不动；所有端都没改动 ⇒ `plan-builds`
  报错、不建草稿。
  **单独重出某一端的 test 包**：dispatch `release.yml`，`tag` 填已存在的 test tag、`platforms`
  填如 `macos`，只重跑这一端并重新指向它在 test-channel 的清单——前提是 `plan-builds` 对这一端
  仍判 `build`（test-channel 已把该端指向本 tag，即补跑时成立）。dispatch 不能强制构建
  `plan-builds` 判 skip 的一端（Windows 例外：dispatch 点名就构建），也替代不了发版：
  补跑要求 tag 已存在（`release` 不勾），而发版（`release` 勾上）本身就会按端判定跑一遍。
  **test 通道（REL-07 / #872）**：`test-channel` 是固定的滚动 prerelease（首次 test 发布时
  自动创建，永不是 latest，勿删），同时放分端清单（`manifest-android.json`、
  `manifest-macos.json`、`manifest-windows.json`，外加给旧版 Android test 包读的老格式
  `manifest.json`）和清单指向的安装包。每构建一端，`tools/release/point-test-channel.sh`
  ① 上传安装包（macOS 另带手动安装用的 dmg）② 清单里每个下载链接都已在 `test-channel`
  才继续，否则拒绝 ③ 覆盖该端清单。它**不删除任何东西**：各端 job 并行、各自只拥有自己那份
  清单与安装包。所有写入完成后，由唯一的 `cleanup-test-channel` job 跑一次
  `tools/release/cleanup-test-channel.sh`（单点、串行、幂等）：删掉没有任何清单指向的版本的
  安装包，再删掉比被指向的最新版本还旧、且自己没被指向的 test 草稿（连同 tag）；本次 run
  自己的 tag 不删（补跑旧 tag 不能把正在跑的 release 删掉）。所以
  `test-channel` 里永远只有各端当前那一个包，Releases 页面不出现 `-test.N`。
  重跑旧 tag 的 workflow 不会把指针往回拨。收敛失败只打 **warning**、不判整轮红：
  此时资产已上传、清单已指向，客户端能下载，失败只影响占盘；上传 / 指向失败照旧红，
  且收敛 job 会跳过，不会把失败盖过去。客户端不调 GitHub
  API → 没有匿名限流，设备上也没有 `GH_TOKEN` 要管。
  各端读自己那份：Android 读 `test-channel/manifest-android.json`；桌面壳的更新插件读
  `test-channel/manifest-<端>.json`（版本号含 `-test.` 时由 `tools/release/tauri-config.mjs`
  在构建期写进 endpoint）。客户端直读 GitHub；原先的 Cloudflare 更新 Worker 已随 #860 下线。
- **tag 照打**：tag 负责触发构建，也是各端按端判定的基线（`plan-builds.sh`）；
  test-channel 清单所指的那几个 tag 要留着。
- 桌面注：#852 起桌面 test 包与正式版同一条应用内更新路径（更新插件：检查 → 下载 →
  验签 → 替换 → 重启），只有清单地址不同。#852 之前的 test 包仍是打开下载页，要手动装
  一次新 test 包才能跨过来。

## 3.7 桌面自动更新回归（UPD-06/07，2026-10-03）

**自举性质**：更新类修复只能被**下一跳**用到——`N → N+1` 跑的是 N 的代码。所以要出**两个包**：
**修复载体**（功能全在这一版）+ **stub 载体**（纯 bump，唯一用途是"提供一个可更新到的新版本"）。
起点版本由验收人**手动**从 dmg 装。

**发布顺序不能反**：先发布起点版（目标版还是 draft 时 `releases/latest/download/manifest.json`
是 404，客户端答"没有更新"是**正确行为**），再发布目标版。

1. 发布起点版 → dmg 装进 `/Applications` → 完全退出重开 → 确认
   `defaults read /Applications/P-Pass.app/Contents/Info.plist CFBundleShortVersionString` = 起点版
2. **登出再登录（或重启）** —— 让 launchd 接管壳。不做这步，`kickstart -k` 无物可杀，
   只会验到退化路径
3. 发布目标版
4. App 内点「检查更新」→ 看进度 → 安装 → **App 应自动重启**
5. **通过** = Info.plist 是目标版 ＋ 页脚/设置页显示壳 == 服务（无"版本不一致"）＋ 再检查更新答"已是最新"。
   **允许的降级** = 退化成壳内自重启（日志 `#616:` 会写明原因）——记录走的是哪条路。
   **阻断** = 需要手动 Cmd+Q / 版本停在旧版 / "混版本"状态永不收敛

## 4. 发布流程（流水线验收 / 测试 tag）

- 验收 tag：`v<X.Y.Z>-test.N`（N 递增，不复用）。
- 全链跑 Release workflow 出 draft；验收通过且版本面向用户才 publish。

## 4.1 CI 按域分块（CI-01，2026-08-12）

旧 pr.yml（每次 push 全量跑四 job）拆成按 paths 门控的域 workflow，
纯 docs/卡片提交零 CI：

- `ci-rust.yml`（crates/** Cargo.* config/** assets/i18n/** tools/arch-check.sh）
  → lint + test + arch-check + deny；T-070 scenarios 挪到 e2e.yml 的
  nightly + tag 门禁。
- `ci-android.yml`（apps/android/** assets/i18n/**）→ 单测 + APK。
- `ci-desktop.yml`（apps/desktop/** assets/**）→ src-tauri lib tests + cargo-deny + vite build。
  #1555：Linux 桌面检查（`desktop (ubuntu-latest)`）整个移除（P-Pass 不发 Linux 安装包），桌面检查
  只剩 `desktop (windows-latest)`：PR、push 到 main 与发版调用均按影响图/全量运行（#2089 已开启 PR 对称门禁）；cargo-deny 与
  vite build 不再带平台判断，跟着 Windows 跑。
- 五条 lane（`ci-rust` / `ci-desktop` / `ci-android` / `ci-ios` / `ci-docs`）带 `concurrency`；
  其余 workflow（`ci-identity`、`ci-dco`、`ci-secrets`、`ci-review`、`e2e`、`release`、`repair-manifests`）没有。
  #1468 起这五条的 group 带事件名，`cancel-in-progress` 只对 push 到 main 为 false（正在跑的全量不取消、
  排队只留最新），其余事件照旧取消旧 run。例外：手动触发 ci-ios 且 `testflight_version` 非空时，
  正在跑的 TestFlight 上传也不取消（`cancel-in-progress` 为
  `github.event_name != 'push' && inputs.testflight_version == ''`），新 run 排队等它。
  由 `tools/test-ci-lane-invariants.sh` 判红。
- release.yml 加 `platforms` dispatch 输入（android/macos/windows 逗号
  组合，留空=all）；发版（release=true）按端构建：正式 tag 看版本号（#838；#788 起含 Windows），
  test tag 看改动路径（#852）。
- R2 镜像：**2026-08-25 已撤除**。资产只从 GitHub release 下载提供，
  update manifest 恒指 GitHub 直链。撤除原因是耦合方向错（manifest 在
  镜像之前就写死镜像地址，镜像失败则带着坏 manifest 出门且签名无法手改），
  要重开必须先修 `REL-04`。

## 4.2 iOS / TestFlight（#348）

- iOS 只走 TestFlight（没有侧载 / 自更新）。`release.yml` 的 `ios` job 归档、用 App Store Connect **云托管签名**签名并上传
  （GitHub Secrets 里的 API 密钥 `ASC_KEY_ID` / `ASC_ISSUER_ID` / `ASC_KEY_P8`，App Manager 角色；全程没有 p12）。
  缺任一 secret ⇒ 该 job 干净跳过，Release 正文标注「未上传 TestFlight」。
- 签名只发生在导出：归档 `CODE_SIGNING_ALLOWED=NO`（无证书、不连 Apple），再给 .app 补 ad-hoc 签名把
  entitlements 带进归档；`-exportArchive`（app-store-connect）带 `-allowProvisioningUpdates` + API 密钥走云签名。
  **CI 运行时绝不新建证书**——以前归档也带签名更新参数，全新 runner 每跑一次新建一张开发证书，撞满上限
  （run 40298231858）。门禁 `tools/ios/check-testflight-signing.sh`（ci-ios 里跑，带反证自测）。
  只读列证书清单：`gh workflow run ci-ios.yml --ref <分支> -f list_certificates=true`（不吊销，吊销由人做）。
- 版本线：`release/versions.json` 有 `ios` 项（正式 tag 用它）；test tag 与其它端一样用 tag 名。涨号用
  `tools/bump-version.sh --platform ios <版本>`（同时改 `PPASS_FALLBACK_VERSION`）。构建号（`CFBundleVersion`）由
  `tools/ios/stamp-version.sh` 换算：同一个完整版本串永远得到同一个号；App Store Connect 拒收重复构建号，
  所以补跑已上传的 tag 是空操作（脚本先查 ASC，已在就跳过）。
- 「谁改了才构建谁」：`plan-builds.sh` 判 `ios=build|skip`（没有 reuse：TestFlight 不能重复收同一构建）。
  test tag 比对 `test-channel/manifest-ios.json`（上传成功后写入）；正式 tag 比对 `versions.json.ios` 与上一个正式 tag。
  改了 iOS 输入（apps/ios、tools/build-ios-*、crates/transport、Android `strings.xml` 等）却没涨 `ios` 号 ⇒
  `check-version-bump.sh` 让正式 tag 变红。上传失败想重发正式版：涨 `ios` 号再打 tag。
- 不打 tag 手动跑（任意分支）：`gh workflow run ci-ios.yml --ref <分支> -f testflight_version=vX.Y.Z-test.N`
  （必须是 test / beta 版本；每次重试 N 加一）。本机：`PPF_BUILD_VERSION=… tools/ios/testflight-upload.sh --archive-only`。
- Info.plist 声明 `ITSAppUsesNonExemptEncryption=NO`：只用系统标准传输加密（TLS / QUIC），属出口合规豁免。
- 新机器环境搭建：[ios-dev-setup.md](ios-dev-setup.md)。

## 4.3 供应链保证（#1151）

- 来源证明：独立的 `attest` job 对本次**构建出来的**每个资产生成 SLSA provenance（macOS dmg / `.app.tar.gz`、
  Windows 安装包与 `daemon.exe` / `testclient.exe`、Android APK）。构建 job 不拿 `id-token` / `attestations`。
  验证：`gh attestation verify <文件> -R hawkeye-xb/P-Pass`。复用的产物（`android-reuse` / `macos-reuse` / `windows-reuse`）不重新证明，
  以其原发布版本为准。
- 签名凭据（Apple p12、Android keystore）只在各自的签名步骤出现。macOS：`tools/bundle-desktop-macos.sh` 分两个阶段
  （`PPF_BUNDLE_PHASE=build` 无凭据装依赖；`sign` 在钥匙串建好之后才跑）；Android：gradle 只出 unsigned，
  单独一步 `zipalign -c` + `apksigner`。门禁：`python3 tools/release/test-secret-isolation.py --self-test`（ci-docs lane）。
- 复用与 `repair-manifests.yml` **不重新签名**已发布字节：沿用已发布清单里的原更新签名并用本通道公钥验过
  （`tools/release/carry-signature.sh`）；找不到验得过的签名 ⇒ 红，改走新 tag 发版。
- 下载上限：桌面壳（`crates/platform/src/update_limits.rs`，由 `update_install.rs` 使用）与 Android（`UpdateChecker.kt`）
  给更新清单（30 秒）和安装包（256 MiB、总时长 60 分钟；Android 清单另有 1 MiB 上限）设上限，超了就中止下载。
  桌面端的清单在 updater 插件内部读取，只能靠时长兜底。

## 5. 版本覆盖禁令（记住）

- `git tag -l "v<ver>"` 存在 = 该版本号**已占用**。往高 bump 或用预发布
  后缀。
- 旧 tag 永不删除/挪动（挪 tag 会破坏已发产物的可复现性）。
- `CHANGELOG.md` 段落只追加：发布后不再重写过去版本。

---

## 附录：发版实况（2026-09-16 从旧队列文件迁入）

- 正式产物走 CI：GitHub 网页 Actions → Release → Run workflow，`platforms`
  填 `android,macos`（Android 出签名 APK；macOS 未签名，「右键 → 打开」
  过 Gatekeeper）。本机 `gh` 的用法同 §3 步骤 5。
- 调管线只用 workflow_dispatch，不打测试 tag（tag 纪律见 `AGENTS.md`）。
- **Secrets 实况（2026-08-25 核实）**：`CLOUDFLARE_API_TOKEN` /
  `CLOUDFLARE_ACCOUNT_ID` / `ANDROID_KEYSTORE_*` / `UPDATE_SIGNING_KEY` /
  `APPLE_*` 全部在位。
- **触发节奏**：ci-rust/ci-android/ci-desktop/site build 随 push（paths 门控）；
  e2e 走 nightly 03:30 + tag + PR 标签，也可 dispatch；artifacts（dogfood
  裸二进制）仅 Linux 自动，macOS/Windows 只手动；release 走 tag `v*` 或
  dispatch。
