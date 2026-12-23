#!/usr/bin/env python3
r"""Static anti-leak gate for cross-platform i18n invariants (#2422).

Enforces three structural rules across iOS, Android, Desktop, and shared i18n resources:
  1. iOS non-test Swift sources must not bypass in-app language state (`L.currentBundle` /
     `L.currentLocale` / `L.currentPreferredLanguages` / `L.byteCount`):
       - `Bundle.main` (except allowlisted metadata-only `.infoDictionary` / `.bundleIdentifier`),
         including multi-line member access
       - `bundle: Bundle[?] = .main` or `bundle: .main`
       - `Locale.current` / `Locale.autoupdatingCurrent` / `locale: Locale[?] = .current`,
         including multi-line member access
       - `Locale.preferredLanguages` (including multi-line member access)
       - `ByteCountFormatter` / `ByteCountFormatter.string(` (including multi-line member access)
       - bare `.formatted(...)` without `.locale(`
  2. Non-test iOS Swift sources (`apps/ios/`) and Android Kotlin/Java sources
     (`apps/android/app/src/main/`) must not contain hardcoded Han characters (`[\u4e00-\u9fff]`)
     outside comments, code-level debug/log calls (`assertionFailure`, `preconditionFailure`,
     `AppLog.log`, `PLog.*`, `Log.*`), and registered internal non-UI allowlist files.
  3. English resource files (`values/strings*.xml`, `en.lproj/*.strings(dict)`,
     `assets/i18n/en.json`, `apps/desktop/src/i18n/en.json`) must not contain Han characters or
     full-width CJK punctuation `[「」『』【】（）《》，。、；：！？]`, except `language_zh = "中文"`.
     `.strings` scanning evaluates every entry on a line and decodes Apple Unicode escapes
     (`\UXXXX`, `\uXXXX`, `\u{...}`).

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
        re.compile(r"\bBundle\s*\.\s*main\b(?!\s*\.\s*(?:infoDictionary|bundleIdentifier)\b)"),
        "Bundle.main bypasses L.currentBundle (use nil/L.currentBundle)",
    ),
    (
        re.compile(r":\s*Bundle\??\s*=\s*\.\s*main\b"),
        "default parameter `= .main` bypasses L.currentBundle",
    ),
    (
        re.compile(r"\bbundle\s*:\s*\.\s*main\b"),
        "`bundle: .main` bypasses L.currentBundle",
    ),
    (
        re.compile(r"\bLocale\s*\.\s*(?:current|autoupdatingCurrent)\b"),
        "Locale.current/autoupdatingCurrent bypasses L.currentLocale",
    ),
    (
        re.compile(r":\s*Locale\??\s*=\s*\.\s*(?:current|autoupdatingCurrent)\b"),
        "Locale default `= .current` bypasses L.currentLocale",
    ),
    (
        re.compile(r"\blocale\s*:\s*\.\s*(?:current|autoupdatingCurrent)\b"),
        "`locale: .current` bypasses L.currentLocale",
    ),
    (
        re.compile(r"\bLocale\s*\.\s*preferredLanguages\b"),
        "Locale.preferredLanguages bypasses L.currentPreferredLanguages",
    ),
    (
        re.compile(r"\bByteCountFormatter(?:\s*\.\s*string)?\s*\("),
        "ByteCountFormatter ignores L.currentLocale (use L.byteCount)",
    ),
]

FORMATTED_CALL_RE = re.compile(r"\.\s*formatted\s*\(")
LOCALE_BIND_RE = re.compile(r"\.\s*locale\s*\(")
DEBUG_LOG_CALL_RE = re.compile(
    r"\b(?:assertionFailure|preconditionFailure|AppLog\s*\.\s*log|PLog\s*\.\s*[diwev]|Log\s*\.\s*[diwev])\s*\("
)
STRINGS_ENTRY_RE = re.compile(r'"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;', re.DOTALL)


def lex_strip_comments(text: str, lang: str) -> tuple[str, list[bool]]:
    """Strip // and nested /* */ comments while preserving string/interpolation state and line numbers.

    Returns `(cleaned_text, code_mask)` where `code_mask[k]` is True iff char `k` is outside
    string/char literals (including inside Swift `\\#*(...)` and Kotlin `${...}` interpolations).
    """
    out: list[str] = []
    mask: list[bool] = []
    i = 0
    n = len(text)
    in_line = False
    in_block = 0
    # Stack frames: ("code", 0) | ("interp_paren", depth) | ("interp_brace", depth) | ("str", hashes, is_triple)
    stack: list[tuple[str, int, bool] | tuple[str, int]] = [("code", 0)]

    def emit(s: str, is_code: bool) -> None:
        out.append(s)
        mask.extend([is_code] * len(s))

    while i < n:
        ch = text[i]
        if in_line:
            if ch == "\n":
                in_line = False
                emit("\n", True)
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
                    emit("\n", True)
                i += 1
            continue

        top = stack[-1]
        kind = top[0]

        if kind in ("code", "interp_paren", "interp_brace"):
            if text[i : i + 2] == "//":
                in_line = True
                i += 2
                continue
            if text[i : i + 2] == "/*":
                in_block = 1
                i += 2
                continue

            if lang == "swift" and ch == "#":
                j = i
                while j < n and text[j] == "#":
                    j += 1
                hashes = j - i
                if text[j : j + 3] == '"""':
                    emit(text[i : j + 3], False)
                    stack.append(("str", hashes, True))
                    i = j + 3
                    continue
                if j < n and text[j] == '"':
                    emit(text[i : j + 1], False)
                    stack.append(("str", hashes, False))
                    i = j + 1
                    continue

            if lang in ("swift", "kt") and text[i : i + 3] == '"""':
                emit('"""', False)
                stack.append(("str", 0, True))
                i += 3
                continue

            if ch == '"':
                emit('"', False)
                stack.append(("str", 0, False))
                i += 1
                continue

            if lang == "kt" and ch == "'":
                # Single-quoted char literal in Kotlin (avoid treating '"' as string opener)
                j = i + 1
                if j < n and text[j] == "\\":
                    j += 2
                elif j < n:
                    j += 1
                if j < n and text[j] == "'":
                    emit(text[i : j + 1], False)
                    i = j + 1
                    continue

            if kind == "interp_paren":
                if ch == "(":
                    stack[-1] = ("interp_paren", top[1] + 1)
                elif ch == ")":
                    depth = top[1] - 1
                    if depth == 0:
                        stack.pop()
                        emit(ch, False)
                        i += 1
                        continue
                    stack[-1] = ("interp_paren", depth)
                emit(ch, True)
                i += 1
                continue

            if kind == "interp_brace":
                if ch == "{":
                    stack[-1] = ("interp_brace", top[1] + 1)
                elif ch == "}":
                    depth = top[1] - 1
                    if depth == 0:
                        stack.pop()
                        emit(ch, False)
                        i += 1
                        continue
                    stack[-1] = ("interp_brace", depth)
                emit(ch, True)
                i += 1
                continue

            emit(ch, True)
            i += 1
            continue

        # Inside string literal: ("str", hashes, is_triple)
        _, hashes, is_triple = top  # type: ignore[misc]
        end_delim = ('"""' if is_triple else '"') + ("#" * hashes)

        if lang == "swift":
            interp_prefix = "\\" + ("#" * hashes) + "("
            if text.startswith(interp_prefix, i):
                emit(interp_prefix, False)
                stack.append(("interp_paren", 1))
                i += len(interp_prefix)
                continue
            esc_prefix = "\\" + ("#" * hashes)
            if text.startswith(esc_prefix, i) and i + len(esc_prefix) < n:
                emit(text[i : i + len(esc_prefix) + 1], False)
                i += len(esc_prefix) + 1
                continue
        elif lang == "kt":
            if text.startswith("${", i):
                emit("${", False)
                stack.append(("interp_brace", 1))
                i += 2
                continue
            if not is_triple and ch == "\\" and i + 1 < n:
                emit(text[i : i + 2], False)
                i += 2
                continue
        elif lang == "strings":
            if ch == "\\" and i + 1 < n:
                emit(text[i : i + 2], False)
                i += 2
                continue

        if text.startswith(end_delim, i):
            emit(end_delim, False)
            stack.pop()
            i += len(end_delim)
            continue

        emit(ch, False)
        i += 1

    return "".join(out), mask


def _is_code_match(text: str, code_mask: list[bool], start: int, end: int) -> bool:
    return any(
        not text[idx].isspace() and code_mask[idx]
        for idx in range(start, end)
    ) and all(
        text[idx].isspace() or code_mask[idx]
        for idx in range(start, end)
    )


def _find_matching_paren(text: str, open_idx: int, code_mask: list[bool]) -> int | None:
    """Return index of closing ')' matching text[open_idx] == '(', honoring code_mask."""
    n = len(text)
    depth = 0
    i = open_idx
    while i < n:
        if code_mask[i]:
            ch = text[i]
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    return i
        i += 1
    return None


def strip_non_ui_debug_calls(text: str, code_mask: list[bool]) -> str:
    """Strip arguments of real code-level assertionFailure / AppLog / PLog / Log calls, keeping newlines."""
    out: list[str] = []
    pos = 0
    for m in DEBUG_LOG_CALL_RE.finditer(text):
        if m.start() < pos:
            continue
        if not _is_code_match(text, code_mask, m.start(), m.end()):
            continue
        open_idx = m.end() - 1
        close_idx = _find_matching_paren(text, open_idx, code_mask)
        if close_idx is None:
            continue
        out.append(text[pos : open_idx + 1])
        span = text[open_idx + 1 : close_idx]
        out.append("\n" * span.count("\n"))
        out.append(")")
        pos = close_idx + 1
    out.append(text[pos:])
    return "".join(out)


def decode_apple_strings_escapes(raw: str) -> str:
    """Decode Apple .strings escape sequences (\\UXXXX, \\uXXXX, \\u{...}, \\\", \\\\, \\n, \\r, \\t)."""
    out: list[str] = []
    i = 0
    n = len(raw)
    hex_chars = frozenset("0123456789abcdefABCDEF")
    while i < n:
        if raw[i] != "\\" or i + 1 >= n:
            out.append(raw[i])
            i += 1
            continue
        nxt = raw[i + 1]
        if nxt == "\\":
            out.append("\\")
            i += 2
        elif nxt == '"':
            out.append('"')
            i += 2
        elif nxt == "n":
            out.append("\n")
            i += 2
        elif nxt == "r":
            out.append("\r")
            i += 2
        elif nxt == "t":
            out.append("\t")
            i += 2
        elif nxt in ("U", "u"):
            if nxt == "u" and i + 2 < n and raw[i + 2] == "{":
                close = raw.find("}", i + 3)
                if close != -1 and 1 <= close - (i + 3) <= 6 and all(c in hex_chars for c in raw[i + 3 : close]):
                    cp = int(raw[i + 3 : close], 16)
                    if cp <= 0x10FFFF:
                        out.append(chr(cp))
                        i = close + 1
                        continue
            if i + 6 <= n and all(c in hex_chars for c in raw[i + 2 : i + 6]):
                out.append(chr(int(raw[i + 2 : i + 6], 16)))
                i += 6
                continue
            out.append(raw[i : i + 2])
            i += 2
        else:
            out.append(raw[i : i + 2])
            i += 2
    return "".join(out)


def read_strings_text(fp: Path) -> str:
    """Decode Apple .strings files supporting UTF-16 (LE/BE BOM or BOM-less), UTF-8 BOM, and UTF-8."""
    raw = fp.read_bytes()
    if raw.startswith((b"\xff\xfe\x00\x00", b"\x00\x00\xfe\xff")):
        return raw.decode("utf-32", errors="replace")
    if raw.startswith((b"\xff\xfe", b"\xfe\xff")):
        return raw.decode("utf-16", errors="replace")
    if raw.startswith(b"\xef\xbb\xbf"):
        return raw.decode("utf-8-sig", errors="replace")
    if b"\x00" in raw:
        even_nuls = raw[0::2].count(0)
        odd_nuls = raw[1::2].count(0)
        if odd_nuls > even_nuls:
            return raw.decode("utf-16-le", errors="replace")
        if even_nuls > odd_nuls:
            return raw.decode("utf-16-be", errors="replace")
    return raw.decode("utf-8", errors="replace")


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
            cleaned, code_mask = lex_strip_comments(raw, "swift")

            # Rule 1: bypass checks
            if rel_posix not in IOS_RULE1_EXCLUDED_FILES:
                for pat, msg in RULE1_PATTERNS:
                    for m in pat.finditer(cleaned):
                        if not _is_code_match(cleaned, code_mask, m.start(), m.end()):
                            continue
                        ln = _line_number(cleaned, m.start())
                        snippet = re.sub(r"\s+", " ", m.group(0)).strip()
                        errors.append(f"[rule1:ios-locale-bypass] {rel_posix}:{ln}: {msg} (`{snippet}`)")

                for m in FORMATTED_CALL_RE.finditer(cleaned):
                    if not _is_code_match(cleaned, code_mask, m.start(), m.end()):
                        continue
                    open_idx = m.end() - 1
                    close_idx = _find_matching_paren(cleaned, open_idx, code_mask)
                    if close_idx is None:
                        continue
                    args = cleaned[open_idx + 1 : close_idx]
                    args_mask = code_mask[open_idx + 1 : close_idx]
                    has_locale = any(
                        _is_code_match(args, args_mask, lm.start(), lm.end())
                        for lm in LOCALE_BIND_RE.finditer(args)
                    )
                    if not has_locale:
                        ln = _line_number(cleaned, m.start())
                        snippet = cleaned[m.start() : min(close_idx + 1, m.start() + 60)].replace("\n", " ")
                        errors.append(
                            f"[rule1:ios-locale-bypass] {rel_posix}:{ln}: `.formatted(...)` must bind `.locale(...)` (`{snippet}`)"
                        )

            # Rule 2: hardcoded CJK in non-test Swift
            if rel_posix not in RULE2_ALLOWLIST_FILES:
                no_debug = strip_non_ui_debug_calls(cleaned, code_mask)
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
                cleaned, code_mask = lex_strip_comments(raw, "kt")
                no_debug = strip_non_ui_debug_calls(cleaned, code_mask)
                for ln, line in enumerate(no_debug.splitlines(), 1):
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

    # Rule 3b: iOS en.lproj/*.strings (all entries per line + Unicode escape decoding)
    if ios_en_lproj.is_dir():
        for fp in sorted(ios_en_lproj.glob("*.strings")):
            if not fp.is_file():
                continue
            scanned_en_resources += 1
            rel_posix = fp.relative_to(root).as_posix()
            cleaned, _ = lex_strip_comments(read_strings_text(fp), "strings")
            last_end = 0
            for m in STRINGS_ENTRY_RE.finditer(cleaned):
                residual = cleaned[last_end : m.start()]
                if residual.strip():
                    decoded_res = decode_apple_strings_escapes(residual)
                    if EN_BAD_RE.search(decoded_res):
                        ln = _line_number(cleaned, last_end)
                        errors.append(
                            f"[rule3:en-resource] {rel_posix}:{ln}: contains CJK or full-width punctuation: {residual.strip()!r}"
                        )
                key = decode_apple_strings_escapes(m.group(1))
                val = decode_apple_strings_escapes(m.group(2))
                if not (
                    (key == "language_zh" and val == "中文")
                    or (key == "language_ja" and val == "日本語")
                ):
                    if EN_BAD_RE.search(val):
                        ln = _line_number(cleaned, m.start())
                        errors.append(
                            f"[rule3:en-resource] {rel_posix}:{ln} [{key}]: contains CJK or full-width punctuation: {val!r}"
                        )
                last_end = m.end()
            tail = cleaned[last_end:]
            if tail.strip():
                decoded_tail = decode_apple_strings_escapes(tail)
                if EN_BAD_RE.search(decoded_tail):
                    ln = _line_number(cleaned, last_end)
                    errors.append(
                        f"[rule3:en-resource] {rel_posix}:{ln}: contains CJK or full-width punctuation: {tail.strip()!r}"
                    )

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


def _write(path: Path, content: str | bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if isinstance(content, bytes):
        path.write_bytes(content)
    else:
        path.write_text(content, encoding="utf-8")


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
    let bid = Bundle
        .main
        .bundleIdentifier
    let info = Bundle
        .main
        .infoDictionary
    let url = "https://example.com" // 尾随中文注释
    let cal: Calendar = .current
    let tz: TimeZone = .current
    func fmt(_ count: Int) -> String {
        AppLog.log("调试日志中文")
        AppLog.log("backup \\(count) 完成")
        AppLog.log("nested \\(String(count)) 完成")
        assertionFailure("断言中文")
        return count.formatted(.number.locale(L.currentLocale))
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
    val count = 1
    val u = "https://example.com" // 中文注释
    val q = '"'
    Log.i("Tag", "真实日志中文")
    PLog.i("Tag", "真实日志中文")
    PLog.i("Tag", "backup ${count} 完成")
}
""",
    )
    _write(
        root / "apps/android/app/src/main/res/values/strings.xml",
        '<resources>\n  <string name="ok">Save</string>\n  <string name="language_zh">中文</string>\n</resources>\n',
    )
    _write(
        root / "apps/ios/PPass/Resources/en.lproj/Localizable.strings",
        '/* 注释中文 */\n"ok" = "Save";\n"literal" = "Literal \\\\U4fdd";\n"language_zh" = "中文";\n',
    )
    _write(root / "apps/ios/PPass/Resources/en.lproj/IOS.strings", '"ok" = "More";\n"language_ja" = "日本語";\n')
    _write(
        root / "apps/ios/PPass/Resources/en.lproj/Utf16Clean.strings",
        b"\xff\xfe" + '"ok" = "Save";\n"language_zh" = "中文";\n'.encode("utf-16-le"),
    )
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

        mutations: list[tuple[str, str, str | bytes, str]] = [
            # Rule 1 single-line
            ("ios default Bundle = .main", "apps/ios/PPass/Home/CleanView.swift", "func a(bundle: Bundle = .main) {}", "rule1:ios-locale-bypass"),
            ("ios call bundle: .main", "apps/ios/PPass/Home/CleanView.swift", 'let x = L.s("k", bundle: .main)', "rule1:ios-locale-bypass"),
            ("ios Bundle.main.localizedString", "apps/ios/PPass/Home/CleanView.swift", 'let x = Bundle.main.localizedString(forKey: "k", value: nil, table: nil)', "rule1:ios-locale-bypass"),
            ("ios default Locale = .current", "apps/ios/PPass/Home/CleanView.swift", "func a(locale: Locale = .current) {}", "rule1:ios-locale-bypass"),
            ("ios Locale.current", "apps/ios/PPass/Home/CleanView.swift", "let l = Locale.current", "rule1:ios-locale-bypass"),
            ("ios Locale.preferredLanguages", "apps/ios/PPass/Home/CleanView.swift", "let langs = Locale.preferredLanguages", "rule1:ios-locale-bypass"),
            ("ios ByteCountFormatter.string", "apps/ios/PPass/Home/CleanView.swift", "let s = ByteCountFormatter.string(fromByteCount: 0, countStyle: .file)", "rule1:ios-locale-bypass"),
            ("ios bare .formatted()", "apps/ios/PPass/Home/CleanView.swift", "let s = 42.formatted()", "rule1:ios-locale-bypass"),
            ("ios .formatted(.number) missing locale", "apps/ios/PPass/Home/CleanView.swift", "let s = 42.formatted(.number)", "rule1:ios-locale-bypass"),
            # Gap 1: Rule 1 multi-line member access
            ("ios multiline Locale.current", "apps/ios/PPass/Home/CleanView.swift", "let l = Locale\n  .current", "rule1:ios-locale-bypass"),
            ("ios multiline Bundle.main", "apps/ios/PPass/Home/CleanView.swift", "let b = Bundle\n  .main", "rule1:ios-locale-bypass"),
            ("ios multiline Locale.preferredLanguages", "apps/ios/PPass/Home/CleanView.swift", "let langs = Locale\n  .preferredLanguages", "rule1:ios-locale-bypass"),
            ("ios multiline ByteCountFormatter.string", "apps/ios/PPass/Home/CleanView.swift", "let s = ByteCountFormatter\n  .string(fromByteCount: 0, countStyle: .file)", "rule1:ios-locale-bypass"),
            ("ios multiline .formatted()", "apps/ios/PPass/Home/CleanView.swift", "let s = 42\n  .formatted()", "rule1:ios-locale-bypass"),
            # Rule 2 basic
            ("ios hardcoded CJK in PPass", "apps/ios/PPass/Home/CleanView.swift", 'let title = "保存"', "rule2:hardcoded-cjk"),
            ("ios hardcoded CJK in PPassCore", "apps/ios/Packages/PPassCore/Sources/PPassCore/Storage/Foo.swift", 'let title = "出错"', "rule2:hardcoded-cjk"),
            ("android hardcoded CJK", "apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/CleanScreen.kt", 'val desc = "更多操作"', "rule2:hardcoded-cjk"),
            # Gap 2: String interpolation with nested quotes & //
            ("ios Swift string interpolation nested URL", "apps/ios/PPass/Home/CleanView.swift", 'let t = Text("\\(String("https://example.com")) 保存")', "rule2:hardcoded-cjk"),
            ("ios Swift raw string interpolation nested URL", "apps/ios/PPass/Home/CleanView.swift", 'let t = #"\\#(String("https://example.com")) 保存"#', "rule2:hardcoded-cjk"),
            ("android Kotlin string interpolation nested URL", "apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/CleanScreen.kt", 'val t = "${foo("https://example.com")} 保存" // 注释', "rule2:hardcoded-cjk"),
            # Gap 3: Pseudo-log calls inside string literals must NOT be exempted
            ("ios string literal containing Log.i", "apps/ios/PPass/Home/CleanView.swift", 'let t = Text("Log.i(保存)")', "rule2:hardcoded-cjk"),
            ("ios string literal containing AppLog.log", "apps/ios/PPass/Home/CleanView.swift", 'let t = Text("AppLog.log(保存)")', "rule2:hardcoded-cjk"),
            ("android string literal containing Log.i", "apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/CleanScreen.kt", 'val t = "Log.i(保存)"', "rule2:hardcoded-cjk"),
            ("android string literal containing PLog.e", "apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/CleanScreen.kt", 'val t = "PLog.e(中文)"', "rule2:hardcoded-cjk"),
            # Rule 3 basic + Gap 4: multi-entry same line & Unicode escapes
            ("android values/strings.xml CJK", "apps/android/app/src/main/res/values/strings.xml", '<resources><string name="bad">保存</string></resources>', "rule3:en-resource"),
            ("ios en.lproj IOS.strings full-width punct", "apps/ios/PPass/Resources/en.lproj/IOS.strings", '"bad" = "Save 「now」";\n', "rule3:en-resource"),
            ("ios en.lproj same-line second entry CJK", "apps/ios/PPass/Resources/en.lproj/IOS.strings", '"ok" = "Save"; "bad" = "保存";\n', "rule3:en-resource"),
            ("ios en.lproj Apple \\U escape CJK", "apps/ios/PPass/Resources/en.lproj/IOS.strings", '"bad" = "\\U4fdd\\U5b58";\n', "rule3:en-resource"),
            ("ios en.lproj lowercase \\u escape CJK", "apps/ios/PPass/Resources/en.lproj/IOS.strings", '"bad" = "\\u4fdd\\u5b58";\n', "rule3:en-resource"),
            ("ios en.lproj \\U escape full-width punct", "apps/ios/PPass/Resources/en.lproj/IOS.strings", '"bad" = "Save\\U300cnow\\U300d";\n', "rule3:en-resource"),
            (
                "ios en.lproj stringsdict full-width comma",
                "apps/ios/PPass/Resources/en.lproj/Localizable.stringsdict",
                '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0"><dict><key>k</key><dict><key>one</key><string>%d item，bad</string></dict></dict></plist>\n',
                "rule3:en-resource",
            ),
            ("assets/i18n/en.json CJK", "assets/i18n/en.json", '{"err.bad": "错误"}\n', "rule3:en-resource"),
            ("desktop en.json full-width punct", "apps/desktop/src/i18n/en.json", '{"ui.bad": "Save（1）"}\n', "rule3:en-resource"),
            # R2 fixes: Swift interpolated UI string vs AppLog & UTF-16/UTF-8 BOM .strings
            ("ios Swift UI string with interpolation and CJK", "apps/ios/PPass/Home/CleanView.swift", 'let t = Text("backup \\(count) 完成")', "rule2:hardcoded-cjk"),
            ("ios trailing CJK after interpolated AppLog", "apps/ios/PPass/Home/CleanView.swift", 'let t = { AppLog.log("backup \\(count) 完成"); return Text("泄漏") }', "rule2:hardcoded-cjk"),
            ("ios en.lproj UTF-16LE BOM \\U escape CJK", "apps/ios/PPass/Resources/en.lproj/IOS.strings", b"\xff\xfe" + '"bad" = "\\U4e2d\\U6587";\n'.encode("utf-16-le"), "rule3:en-resource"),
            ("ios en.lproj UTF-16BE BOM \\U escape CJK", "apps/ios/PPass/Resources/en.lproj/IOS.strings", b"\xfe\xff" + '"bad" = "\\U4e2d\\U6587";\n'.encode("utf-16-be"), "rule3:en-resource"),
            ("ios en.lproj UTF-16LE BOM direct Han", "apps/ios/PPass/Resources/en.lproj/IOS.strings", b"\xff\xfe" + '"bad" = "保存";\n'.encode("utf-16-le"), "rule3:en-resource"),
            ("ios en.lproj UTF-8 BOM \\U escape CJK", "apps/ios/PPass/Resources/en.lproj/IOS.strings", b"\xef\xbb\xbf" + '"bad" = "\\U4e2d\\U6587";\n'.encode("utf-8"), "rule3:en-resource"),
            ("ios en.lproj wrong key with Japanese", "apps/ios/PPass/Resources/en.lproj/IOS.strings", '"other_key" = "日本語";\n', "rule3:en-resource"),
            ("ios en.lproj language_ja wrong value", "apps/ios/PPass/Resources/en.lproj/IOS.strings", '"language_ja" = "日本語テスト";\n', "rule3:en-resource"),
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
