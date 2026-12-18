#!/usr/bin/env python3
"""Static anti-leak gate for cross-platform i18n invariants (#2422).

Enforces three structural rules across iOS, Android, Desktop, and shared i18n resources:
  1. iOS non-test Swift sources must not bypass in-app language state (`L.currentBundle` /
     `L.currentLocale` / `L.currentPreferredLanguages` / `L.byteCount`):
       - `Bundle.main` (except allowlisted metadata-only `.infoDictionary` / `.bundleIdentifier`)
       - `bundle: Bundle[?] = .main` or `bundle: .main`
       - `Locale.current` / `Locale.autoupdatingCurrent` / `locale: Locale[?] = .current`
       - `Locale.preferredLanguages`
       - `ByteCountFormatter` / `ByteCountFormatter.string(`
       - bare `.formatted(...)` without `.locale(`
  2. Non-test iOS Swift sources (`apps/ios/`) and Android Kotlin/Java sources
     (`apps/android/app/src/main/`) must not contain hardcoded Han characters (`[\\u4e00-\\u9fff]`)
     outside comments, debug/log calls (`assertionFailure`, `preconditionFailure`, `AppLog.log`,
     `PLog.*`, `Log.*`), and registered internal non-UI allowlist files.
  3. English resource files (`values/strings*.xml`, `en.lproj/*.strings(dict)`,
     `assets/i18n/en.json`, `apps/desktop/src/i18n/en.json`) must not contain Han characters or
     full-width CJK punctuation `[「」『』【】（）《》，。、；：！？]`, except `language_zh = "中文"`.

Usage:
    python3 tools/check-i18n-leaks.py               # Scan current repository
    python3 tools/check-i18n-leaks.py --root <path> # Scan given root
    python3 tools/check-i18n-leaks.py --self-test   # Run synthetic pass + mutation counter-proofs
"""
from __future__ import annotations

import argparse
import json
import plistlib
import re
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]

HAN_RE = re.compile(r"[\u4e00-\u9fff]")
EN_BAD_RE = re.compile(r"[\u4e00-\u9fff「」『』【】（）《》，。、；：！？]")

IOS_TEST_PARTS = frozenset({
    "Tests",
    "PPassTests",
    "PPassCoreTests",
    "PPassUITests",
    "TransportFFITests",
    ".build",
    "build",
})

IOS_RULE1_EXCLUDED_FILES = frozenset({
    "apps/ios/PPass/I18n/L.swift",
    "apps/ios/PPass/I18n/AppLanguage.swift",
    "apps/ios/PPass/I18n/DiagText.swift",
})

RULE2_ALLOWLIST_FILES = frozenset({
    "apps/ios/PPass/Design/Tokens.generated.swift",
    "apps/ios/Packages/PPassCore/Sources/PPassCore/Storage/DisconnectManifest.swift",
    "apps/android/app/src/main/java/com/hawkeyexb/ppass/backup/DisconnectStateManifest.kt",
})

RULE1_PATTERNS: list[tuple[re.Pattern[str], str]] = [
    (
        re.compile(r"\bBundle\.main\b(?!\.(?:infoDictionary|bundleIdentifier)\b)"),
        "Bundle.main bypasses L.currentBundle (use nil/L.currentBundle)",
    ),
    (
        re.compile(r":\s*Bundle\??\s*=\s*\.main\b"),
        "default parameter `= .main` bypasses L.currentBundle",
    ),
    (
        re.compile(r"\bbundle\s*:\s*\.main\b"),
        "`bundle: .main` bypasses L.currentBundle",
    ),
    (
        re.compile(r"\bLocale\.(?:current|autoupdatingCurrent)\b"),
        "Locale.current/autoupdatingCurrent bypasses L.currentLocale",
    ),
    (
        re.compile(r":\s*Locale\??\s*=\s*\.(?:current|autoupdatingCurrent)\b"),
        "Locale default `= .current` bypasses L.currentLocale",
    ),
    (
        re.compile(r"\blocale\s*:\s*\.(?:current|autoupdatingCurrent)\b"),
        "`locale: .current` bypasses L.currentLocale",
    ),
    (
        re.compile(r"\bLocale\.preferredLanguages\b"),
        "Locale.preferredLanguages bypasses L.currentPreferredLanguages",
    ),
    (
        re.compile(r"\bByteCountFormatter(?:\.string)?\s*\("),
        "ByteCountFormatter ignores L.currentLocale (use L.byteCount)",
    ),
]

FORMATTED_CALL_RE = re.compile(r"\.formatted\s*\(")
DEBUG_LOG_CALL_RE = re.compile(
    r"\b(?:assertionFailure|preconditionFailure|AppLog\.log|PLog\.[diwev]|Log\.[diwev])\s*\("
)
STRINGS_LINE_RE = re.compile(r'^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;')


def strip_swift_or_kt_comments(text: str) -> str:
    """Strip // and nested /* */ comments while preserving string literals and exact line numbers."""
    out: list[str] = []
    i = 0
    n = len(text)
    in_line = False
    in_block = 0
    # str_state is None or (hashes_count, is_triple)
    str_state: tuple[int, bool] | None = None

    while i < n:
        ch = text[i]
        if in_line:
            if ch == "\n":
                in_line = False
                out.append("\n")
            i += 1
            continue

        if in_block > 0:
            if text[i : i + 2] == "/*":
                in_block += 1
                i += 2
            elif text[i : i + 2] == "*/":
                in_block -= 1
                i += 2
            else:
                if ch == "\n":
                    out.append("\n")
                i += 1
            continue

        if str_state is not None:
            hashes, is_triple = str_state
            quote = '"""' if is_triple else '"'
            end_delim = quote + ("#" * hashes)
            esc_prefix = "\\" + ("#" * hashes)
            if text.startswith(esc_prefix, i) and i + len(esc_prefix) < n:
                nxt = text[i + len(esc_prefix)]
                out.append(text[i : i + len(esc_prefix) + 1])
                i += len(esc_prefix) + 1
                # Handle string interpolation `\#(...)` safely if needed by letting normal scan resume on close
                if nxt == "(":
                    # Interpolation inside string could contain strings/parens; keep simple char scan inside string
                    pass
                continue
            if text.startswith(end_delim, i):
                out.append(end_delim)
                i += len(end_delim)
                str_state = None
                continue
            out.append(ch)
            i += 1
            continue

        if text[i : i + 2] == "//":
            in_line = True
            i += 2
            continue

        if text[i : i + 2] == "/*":
            in_block = 1
            i += 2
            continue

        if ch == "#":
            j = i
            while j < n and text[j] == "#":
                j += 1
            hashes = j - i
            if text[j : j + 3] == '"""':
                str_state = (hashes, True)
                out.append(text[i : j + 3])
                i = j + 3
                continue
            if j < n and text[j] == '"':
                str_state = (hashes, False)
                out.append(text[i : j + 1])
                i = j + 1
                continue

        if text[i : i + 3] == '"""':
            str_state = (0, True)
            out.append('"""')
            i += 3
            continue

        if ch == '"':
            str_state = (0, False)
            out.append('"')
            i += 1
            continue

        out.append(ch)
        i += 1

    return "".join(out)


def _find_matching_paren(text: str, open_idx: int) -> int | None:
    """Return index of closing ')' matching text[open_idx] == '(', respecting strings."""
    n = len(text)
    depth = 0
    i = open_idx
    str_state: tuple[int, bool] | None = None
    while i < n:
        ch = text[i]
        if str_state is not None:
            hashes, is_triple = str_state
            quote = '"""' if is_triple else '"'
            end_delim = quote + ("#" * hashes)
            esc_prefix = "\\" + ("#" * hashes)
            if text.startswith(esc_prefix, i) and i + len(esc_prefix) < n:
                i += len(esc_prefix) + 1
                continue
            if text.startswith(end_delim, i):
                i += len(end_delim)
                str_state = None
                continue
            i += 1
            continue

        if ch == "#":
            j = i
            while j < n and text[j] == "#":
                j += 1
            hashes = j - i
            if text[j : j + 3] == '"""':
                str_state = (hashes, True)
                i = j + 3
                continue
            if j < n and text[j] == '"':
                str_state = (hashes, False)
                i = j + 1
                continue
        elif text[i : i + 3] == '"""':
            str_state = (0, True)
            i += 3
            continue
        elif ch == '"':
            str_state = (0, False)
            i += 1
            continue
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return None


def strip_non_ui_debug_calls(text: str) -> str:
    """Strip arguments of assertionFailure / preconditionFailure / AppLog / PLog / Log calls, keeping newlines."""
    out: list[str] = []
    pos = 0
    for m in DEBUG_LOG_CALL_RE.finditer(text):
        if m.start() < pos:
            continue
        open_idx = m.end() - 1
        close_idx = _find_matching_paren(text, open_idx)
        if close_idx is None:
            continue
        out.append(text[pos : open_idx + 1])
        span = text[open_idx + 1 : close_idx]
        out.append("\n" * span.count("\n"))
        out.append(")")
        pos = close_idx + 1
    out.append(text[pos:])
    return "".join(out)


def _line_number(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def _is_ios_test_swift(rel: Path) -> bool:
    return any(part in IOS_TEST_PARTS for part in rel.parts) or rel.name.endswith("Tests.swift")


def scan(root: Path) -> list[str]:
    errors: list[str] = []

    ios_root = root / "apps/ios"
    android_main = root / "apps/android/app/src/main"
    android_values = root / "apps/android/app/src/main/res/values"
    ios_en_lproj = root / "apps/ios/PPass/Resources/en.lproj"
    shared_en_json = root / "assets/i18n/en.json"
    desktop_en_json = root / "apps/desktop/src/i18n/en.json"

    scanned_ios_files = 0
    scanned_android_files = 0
    scanned_en_resources = 0

    # Rules 1 & 2 (iOS Swift)
    if ios_root.is_dir():
        for fp in sorted(ios_root.rglob("*.swift")):
            if not fp.is_file():
                continue
            rel = fp.relative_to(root)
            rel_posix = rel.as_posix()
            if _is_ios_test_swift(rel):
                continue
            scanned_ios_files += 1
            raw = fp.read_text(encoding="utf-8", errors="replace")
            cleaned = strip_swift_or_kt_comments(raw)

            # Rule 1: bypass checks (only for apps/ios/PPass/**/*.swift and Packages Swift sources)
            if rel_posix not in IOS_RULE1_EXCLUDED_FILES:
                for pat, msg in RULE1_PATTERNS:
                    for m in pat.finditer(cleaned):
                        ln = _line_number(cleaned, m.start())
                        errors.append(f"[rule1:ios-locale-bypass] {rel_posix}:{ln}: {msg} (`{m.group(0)}`)")

                for m in FORMATTED_CALL_RE.finditer(cleaned):
                    open_idx = m.end() - 1
                    close_idx = _find_matching_paren(cleaned, open_idx)
                    if close_idx is None:
                        continue
                    args = cleaned[open_idx + 1 : close_idx]
                    if ".locale(" not in args:
                        ln = _line_number(cleaned, m.start())
                        snippet = cleaned[m.start() : min(close_idx + 1, m.start() + 60)].replace("\n", " ")
                        errors.append(
                            f"[rule1:ios-locale-bypass] {rel_posix}:{ln}: `.formatted(...)` must bind `.locale(...)` (`{snippet}`)"
                        )

            # Rule 2: hardcoded CJK in non-test Swift
            if rel_posix not in RULE2_ALLOWLIST_FILES:
                no_debug = strip_non_ui_debug_calls(cleaned)
                for ln, line in enumerate(no_debug.splitlines(), 1):
                    if HAN_RE.search(line):
                        errors.append(f"[rule2:hardcoded-cjk] {rel_posix}:{ln}: {line.strip()[:120]}")

    # Rule 2 (Android non-test Kotlin/Java)
    if android_main.is_dir():
        for ext in ("*.kt", "*.java"):
            for fp in sorted(android_main.rglob(ext)):
                if not fp.is_file():
                    continue
                rel_posix = fp.relative_to(root).as_posix()
                scanned_android_files += 1
                if rel_posix in RULE2_ALLOWLIST_FILES:
                    continue
                raw = fp.read_text(encoding="utf-8", errors="replace")
                cleaned = strip_non_ui_debug_calls(strip_swift_or_kt_comments(raw))
                for ln, line in enumerate(cleaned.splitlines(), 1):
                    if HAN_RE.search(line):
                        errors.append(f"[rule2:hardcoded-cjk] {rel_posix}:{ln}: {line.strip()[:120]}")

    # Rule 3a: Android values/strings*.xml
    if android_values.is_dir():
        for fp in sorted(android_values.glob("strings*.xml")):
            if not fp.is_file():
                continue
            scanned_en_resources += 1
            rel_posix = fp.relative_to(root).as_posix()
            tree_root = ET.parse(fp).getroot()
            for el in tree_root:
                name = el.get("name", "")
                if el.tag == "string":
                    txt = "".join(el.itertext())
                    if name == "language_zh" and txt.strip() == "中文":
                        continue
                    if EN_BAD_RE.search(txt):
                        errors.append(f"[rule3:en-resource] {rel_posix} [{name}]: contains CJK or full-width punctuation: {txt!r}")
                elif el.tag == "plurals":
                    for item in el.findall("item"):
                        q = item.get("quantity", "")
                        txt = "".join(item.itertext())
                        if EN_BAD_RE.search(txt):
                            errors.append(
                                f"[rule3:en-resource] {rel_posix} [{name}/{q}]: contains CJK or full-width punctuation: {txt!r}"
                            )

    # Rule 3b: iOS en.lproj/*.strings
    if ios_en_lproj.is_dir():
        for fp in sorted(ios_en_lproj.glob("*.strings")):
            if not fp.is_file():
                continue
            scanned_en_resources += 1
            rel_posix = fp.relative_to(root).as_posix()
            cleaned = strip_swift_or_kt_comments(fp.read_text(encoding="utf-8", errors="replace"))
            for ln, line in enumerate(cleaned.splitlines(), 1):
                s = line.strip()
                if not s:
                    continue
                m = STRINGS_LINE_RE.match(s)
                if m:
                    key, val = m.group(1), m.group(2)
                    if key == "language_zh" and val == "中文":
                        continue
                    if EN_BAD_RE.search(val):
                        errors.append(f"[rule3:en-resource] {rel_posix}:{ln} [{key}]: contains CJK or full-width punctuation: {val!r}")
                elif EN_BAD_RE.search(s):
                    errors.append(f"[rule3:en-resource] {rel_posix}:{ln}: contains CJK or full-width punctuation: {s!r}")

        # Rule 3c: iOS en.lproj/*.stringsdict
        for fp in sorted(ios_en_lproj.glob("*.stringsdict")):
            if not fp.is_file():
                continue
            scanned_en_resources += 1
            rel_posix = fp.relative_to(root).as_posix()
            data = plistlib.loads(fp.read_bytes())

            def walk_plist(obj: object, path: str) -> None:
                if isinstance(obj, dict):
                    for k, v in obj.items():
                        walk_plist(v, f"{path}.{k}" if path else str(k))
                elif isinstance(obj, list):
                    for idx, item in enumerate(obj):
                        walk_plist(item, f"{path}[{idx}]")
                elif isinstance(obj, str):
                    if EN_BAD_RE.search(obj):
                        errors.append(
                            f"[rule3:en-resource] {rel_posix} [{path}]: contains CJK or full-width punctuation: {obj!r}"
                        )

            walk_plist(data, "")

    # Rule 3d: JSON English dictionaries
    for jp in (shared_en_json, desktop_en_json):
        if jp.is_file():
            scanned_en_resources += 1
            rel_posix = jp.relative_to(root).as_posix()
            data = json.loads(jp.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                for k, v in data.items():
                    if isinstance(v, str):
                        if k == "language_zh" and v == "中文":
                            continue
                        if EN_BAD_RE.search(v):
                            errors.append(
                                f"[rule3:en-resource] {rel_posix} [{k}]: contains CJK or full-width punctuation: {v!r}"
                            )

    if scanned_ios_files == 0 or scanned_android_files == 0 or scanned_en_resources == 0:
        errors.append(
            f"[config] incomplete scan scope (ios={scanned_ios_files}, android={scanned_android_files}, en_res={scanned_en_resources})"
        )

    return errors


def _write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def _build_clean_fixture(root: Path) -> None:
    _write(root / "apps/ios/PPass/I18n/L.swift", 'enum L { static func s(_ k: String) -> String { assertionFailure("缺文案"); return k } }\n')
    _write(root / "apps/ios/PPass/I18n/AppLanguage.swift", "let _ = Locale.preferredLanguages\nlet _ = Bundle.main\n")
    _write(root / "apps/ios/PPass/I18n/DiagText.swift", "let _ = Bundle.main\n")
    _write(root / "apps/ios/PPass/Design/Tokens.generated.swift", 'let note = "设计说明中文"\n')
    _write(root / "apps/ios/Packages/PPassCore/Sources/PPassCore/Storage/DisconnectManifest.swift", 'let doc = "清理清单"\n')
    _write(
        root / "apps/ios/Packages/PPassCore/Sources/PPassCore/Diagnostics/RollingFileLog.swift",
        'let re = #"[^\\s/\\\\"\'()]+\\.jpg"#\n// 中文注释\nlet ok = 1\n',
    )
    _write(
        root / "apps/ios/PPass/Home/CleanView.swift",
        """// 中文注释可以出现
/* 块注释里的中文也允许 */
struct CleanView {
    let bid = Bundle.main.bundleIdentifier
    let info = Bundle.main.infoDictionary
    let cal: Calendar = .current
    let tz: TimeZone = .current
    func fmt(_ n: Int) -> String {
        AppLog.log("调试日志中文")
        assertionFailure("断言中文")
        return n.formatted(.number.locale(L.currentLocale))
    }
}
""",
    )
    _write(root / "apps/ios/PPassTests/SomeTests.swift", 'let s = "测试中文"; let b = Bundle.main; let l = Locale.current\n')

    _write(root / "apps/android/app/src/main/java/com/hawkeyexb/ppass/backup/DisconnectStateManifest.kt", 'val doc = "清单中文"\n')
    _write(
        root / "apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/CleanScreen.kt",
        """// 中文注释
/* 块注释中文 */
fun clean() {
    PLog.i("Tag", "日志中文")
}
""",
    )
    _write(
        root / "apps/android/app/src/main/res/values/strings.xml",
        '<resources>\n  <string name="ok">Save</string>\n  <string name="language_zh">中文</string>\n</resources>\n',
    )
    _write(
        root / "apps/ios/PPass/Resources/en.lproj/Localizable.strings",
        '/* 注释中文 */\n"ok" = "Save";\n"language_zh" = "中文";\n',
    )
    _write(root / "apps/ios/PPass/Resources/en.lproj/IOS.strings", '"ok" = "More";\n')
    _write(
        root / "apps/ios/PPass/Resources/en.lproj/Localizable.stringsdict",
        '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0"><dict><key>k</key><dict><key>one</key><string>%d item</string></dict></dict></plist>\n',
    )
    _write(root / "assets/i18n/en.json", '{"err.ok": "OK"}\n')
    _write(root / "apps/desktop/src/i18n/en.json", '{"ui.ok": "OK"}\n')


def self_test() -> int:
    with tempfile.TemporaryDirectory(prefix="check_i18n_leaks_") as td:
        clean_root = Path(td) / "clean"
        _build_clean_fixture(clean_root)
        clean_errors = scan(clean_root)
        if clean_errors:
            print("FAIL: clean synthetic fixture triggered errors:", file=sys.stderr)
            for err in clean_errors:
                print(f"  {err}", file=sys.stderr)
            return 1

        mutations: list[tuple[str, str, str, str]] = [
            ("ios default Bundle = .main", "apps/ios/PPass/Home/CleanView.swift", "func a(bundle: Bundle = .main) {}", "rule1:ios-locale-bypass"),
            ("ios call bundle: .main", "apps/ios/PPass/Home/CleanView.swift", 'let x = L.s("k", bundle: .main)', "rule1:ios-locale-bypass"),
            ("ios Bundle.main.localizedString", "apps/ios/PPass/Home/CleanView.swift", 'let x = Bundle.main.localizedString(forKey: "k", value: nil, table: nil)', "rule1:ios-locale-bypass"),
            ("ios default Locale = .current", "apps/ios/PPass/Home/CleanView.swift", "func a(locale: Locale = .current) {}", "rule1:ios-locale-bypass"),
            ("ios Locale.current", "apps/ios/PPass/Home/CleanView.swift", "let l = Locale.current", "rule1:ios-locale-bypass"),
            ("ios Locale.preferredLanguages", "apps/ios/PPass/Home/CleanView.swift", "let langs = Locale.preferredLanguages", "rule1:ios-locale-bypass"),
            ("ios ByteCountFormatter.string", "apps/ios/PPass/Home/CleanView.swift", "let s = ByteCountFormatter.string(fromByteCount: 0, countStyle: .file)", "rule1:ios-locale-bypass"),
            ("ios bare .formatted()", "apps/ios/PPass/Home/CleanView.swift", "let s = 42.formatted()", "rule1:ios-locale-bypass"),
            ("ios .formatted(.number) missing locale", "apps/ios/PPass/Home/CleanView.swift", "let s = 42.formatted(.number)", "rule1:ios-locale-bypass"),
            ("ios hardcoded CJK in PPass", "apps/ios/PPass/Home/CleanView.swift", 'let title = "保存"', "rule2:hardcoded-cjk"),
            ("ios hardcoded CJK in PPassCore", "apps/ios/Packages/PPassCore/Sources/PPassCore/Storage/Foo.swift", 'let title = "出错"', "rule2:hardcoded-cjk"),
            ("android hardcoded CJK", "apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/CleanScreen.kt", 'val desc = "更多操作"', "rule2:hardcoded-cjk"),
            ("android values/strings.xml CJK", "apps/android/app/src/main/res/values/strings.xml", '<resources><string name="bad">保存</string></resources>', "rule3:en-resource"),
            ("ios en.lproj IOS.strings full-width punct", "apps/ios/PPass/Resources/en.lproj/IOS.strings", '"bad" = "Save 「now」";\n', "rule3:en-resource"),
            (
                "ios en.lproj stringsdict full-width comma",
                "apps/ios/PPass/Resources/en.lproj/Localizable.stringsdict",
                '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0"><dict><key>k</key><dict><key>one</key><string>%d item，bad</string></dict></dict></plist>\n',
                "rule3:en-resource",
            ),
            ("assets/i18n/en.json CJK", "assets/i18n/en.json", '{"err.bad": "错误"}\n', "rule3:en-resource"),
            ("desktop en.json full-width punct", "apps/desktop/src/i18n/en.json", '{"ui.bad": "Save（1）"}\n', "rule3:en-resource"),
        ]

        for label, rel_path, content, expected_tag in mutations:
            mut_root = Path(td) / f"mut_{abs(hash(label))}"
            _build_clean_fixture(mut_root)
            _write(mut_root / rel_path, content)
            errs = scan(mut_root)
            if not any(expected_tag in e for e in errs):
                print(f"FAIL: mutation `{label}` was not caught with `{expected_tag}`. Got: {errs}", file=sys.stderr)
                return 1

    print(f"ok: check-i18n-leaks self-test passed (clean fixture + {len(mutations)} counter-proof mutations)")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Check iOS/Android/Desktop i18n leaks")
    parser.add_argument("--root", type=Path, default=REPO, help="Repository root to scan")
    parser.add_argument("--self-test", action="store_true", help="Run synthetic counter-proof self-tests")
    args = parser.parse_args()

    if args.self_test:
        return self_test()

    errors = scan(args.root.resolve())
    if errors:
        for e in errors:
            print(e, file=sys.stderr)
        print(f"FAILED: {len(errors)} i18n leak(s) detected", file=sys.stderr)
        return 1

    print("ok: check-i18n-leaks passed (0 locale/bundle bypasses, 0 hardcoded CJK, clean English resources)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
