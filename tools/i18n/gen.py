#!/usr/bin/env python3
"""Deterministic offline i18n generator for P-Pass.

Reads `i18n/locales.json` and the 6 zero-coupling neutral JSON source buckets:
  - i18n/protocol/<locale>.json        -> assets/i18n/<stem>.json + Android/iOS copies
  - i18n/mobile/<locale>.json          -> Android strings.xml + iOS Localizable.{strings,stringsdict}
  - i18n/android/<locale>.json         -> Android strings_android_only.xml
  - i18n/ios/<locale>.json             -> iOS IOS.strings + InfoPlist.strings
  - i18n/desktop-web/<locale>.json     -> apps/desktop/src/i18n/<stem>.json (merged with desktop-native)
  - i18n/desktop-native/<locale>.json  -> crates/diag/generated/desktop-native/<stem>.json

Usage:
  python3 -B -I tools/i18n/gen.py          # Generate changed files and remove orphans
  python3 -B -I tools/i18n/gen.py --check  # Fail on drift, orphan outputs, or stale reviewedSource
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import unicodedata
from pathlib import Path
from typing import Any
from xml.sax.saxutils import escape as xml_escape

REPO_ROOT = Path(__file__).resolve().parents[2]

BUCKETS = (
    "protocol",
    "mobile",
    "android",
    "ios",
    "desktop-web",
    "desktop-native",
)

ALLOWED_LOCALE_FIELDS = frozenset({
    "code",
    "nativeName",
    "bcp47",
    "legacyAliases",
    "legacyFileStem",
    "androidDir",
    "iosLproj",
    "nsis",
    "pluralCategories",
    "scriptGuard",
    "direction",
    "enabledScopes",
})

ALLOWED_REGISTRY_FIELDS = frozenset({
    "schemaVersion",
    "defaultLocale",
    "unsupportedScriptFallback",
    "explicitDefaultFallbackTags",
    "locales",
})

VALID_PLURAL_CATEGORIES = ("zero", "one", "two", "few", "many", "other")
VALID_SCRIPT_GUARDS = frozenset({"none", "no-han-no-cjk-punct", "no-simplified-han"})
VALID_DIRECTIONS = frozenset({"ltr", "rtl"})
VALID_ARG_TYPES = frozenset({"int", "string"})
VALID_IOS_TABLES = frozenset({"IOS", "InfoPlist"})
FORBIDDEN_PLURAL_KEYS = frozenset({"pluralVars", "pluralBy2", "plurals", "pluralForms", "selectors"})

PLACEHOLDER_RE = re.compile(r"\{([A-Za-z_][A-Za-z0-9_]*)\}")
IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
FINGERPRINT_RE = re.compile(r"^sha256:[0-9a-f]{16}$")


class I18nError(Exception):
    """Raised when registry, source schemas, translations, or outputs fail validation."""


def normalize_text(text: str) -> str:
    return unicodedata.normalize("NFC", text).replace("\r\n", "\n")


def compute_source_fingerprint(en_entry: dict[str, Any]) -> str:
    """Compute a deterministic source anchor fingerprint for an English message entry."""
    args = [[a["name"], a["type"]] for a in en_entry.get("args", [])]
    plural_by = en_entry.get("pluralBy")
    payload: dict[str, Any] = {
        "args": args,
        "pluralBy": plural_by if plural_by is not None else None,
    }
    if "text" in en_entry:
        payload["text"] = normalize_text(en_entry["text"])
    else:
        payload["forms"] = {
            cat: normalize_text(val)
            for cat, val in sorted(en_entry["forms"].items())
        }
    canonical = json.dumps(payload, ensure_ascii=False, separators=(",", ":"), sort_keys=True)
    digest = hashlib.sha256(canonical.encode("utf-8")).hexdigest()[:16]
    return f"sha256:{digest}"


def load_json_file(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except OSError as exc:
        raise I18nError(f"cannot read {path}: {exc}") from exc
    except json.JSONDecodeError as exc:
        raise I18nError(f"invalid JSON in {path}: {exc}") from exc


def validate_registry(root: Path) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    reg_path = root / "i18n" / "locales.json"
    reg = load_json_file(reg_path)
    if not isinstance(reg, dict):
        raise I18nError(f"{reg_path}: root must be an object")

    unknown_top = set(reg.keys()) - ALLOWED_REGISTRY_FIELDS
    if unknown_top:
        raise I18nError(f"{reg_path}: disallowed top-level fields: {sorted(unknown_top)}")

    if reg.get("schemaVersion") != 1:
        raise I18nError(f"{reg_path}: schemaVersion must be 1")
    if reg.get("defaultLocale") != "en":
        raise I18nError(f"{reg_path}: defaultLocale must be 'en'")
    if reg.get("unsupportedScriptFallback") != "en":
        raise I18nError(f"{reg_path}: unsupportedScriptFallback must be 'en'")

    fallback_tags = reg.get("explicitDefaultFallbackTags")
    if not isinstance(fallback_tags, list) or not all(isinstance(t, str) and t for t in fallback_tags):
        raise I18nError(f"{reg_path}: explicitDefaultFallbackTags must be a list of non-empty strings")

    locales = reg.get("locales")
    if not isinstance(locales, list) or not locales:
        raise I18nError(f"{reg_path}: locales must be a non-empty list")

    seen: dict[str, set[str]] = {
        "code": set(),
        "legacyFileStem": set(),
        "androidDir": set(),
        "iosLproj": set(),
    }
    has_en = False
    for idx, loc in enumerate(locales):
        if not isinstance(loc, dict):
            raise I18nError(f"{reg_path}: locales[{idx}] must be an object")
        extra = set(loc.keys()) - ALLOWED_LOCALE_FIELDS
        if extra:
            raise I18nError(
                f"{reg_path}: locales[{idx}] ({loc.get('code')}) contains disallowed non-client fields: {sorted(extra)}"
            )
        missing = ALLOWED_LOCALE_FIELDS - set(loc.keys())
        if missing:
            raise I18nError(
                f"{reg_path}: locales[{idx}] ({loc.get('code')}) missing required fields: {sorted(missing)}"
            )
        code = loc["code"]
        if code == "en":
            has_en = True
        for field in seen:
            val = loc[field]
            if not isinstance(val, str) or not val:
                raise I18nError(f"{reg_path}: locale {code!r} field {field!r} must be a non-empty string")
            if val in seen[field]:
                raise I18nError(f"{reg_path}: duplicate {field} value {val!r}")
            seen[field].add(val)

        if not isinstance(loc["nativeName"], str) or not loc["nativeName"]:
            raise I18nError(f"{reg_path}: locale {code!r} nativeName must be non-empty string")
        if not isinstance(loc["bcp47"], str) or not loc["bcp47"]:
            raise I18nError(f"{reg_path}: locale {code!r} bcp47 must be non-empty string")
        if not isinstance(loc["nsis"], str) or not loc["nsis"]:
            raise I18nError(f"{reg_path}: locale {code!r} nsis must be non-empty string")
        if not isinstance(loc["legacyAliases"], list) or not all(isinstance(a, str) and a for a in loc["legacyAliases"]):
            raise I18nError(f"{reg_path}: locale {code!r} legacyAliases must be a list of non-empty strings")

        cats = loc["pluralCategories"]
        if (
            not isinstance(cats, list)
            or not cats
            or "other" not in cats
            or len(set(cats)) != len(cats)
            or not all(c in VALID_PLURAL_CATEGORIES for c in cats)
        ):
            raise I18nError(f"{reg_path}: locale {code!r} invalid pluralCategories: {cats!r}")

        if loc["scriptGuard"] not in VALID_SCRIPT_GUARDS:
            raise I18nError(f"{reg_path}: locale {code!r} invalid scriptGuard: {loc['scriptGuard']!r}")
        if loc["direction"] not in VALID_DIRECTIONS:
            raise I18nError(f"{reg_path}: locale {code!r} invalid direction: {loc['direction']!r}")

        scopes = loc["enabledScopes"]
        if not isinstance(scopes, list) or not all(s in BUCKETS for s in scopes) or len(set(scopes)) != len(scopes):
            raise I18nError(f"{reg_path}: locale {code!r} invalid enabledScopes: {scopes!r}")

    if not has_en:
        raise I18nError(f"{reg_path}: default locale 'en' must be registered")

    en_loc = next(l for l in locales if l["code"] == "en")
    if set(en_loc["enabledScopes"]) != set(BUCKETS):
        raise I18nError(f"{reg_path}: default locale 'en' must enable all buckets")

    return reg, locales


def extract_and_check_placeholders(text: str, declared_args: list[dict[str, str]], ctx: str) -> None:
    if not isinstance(text, str):
        raise I18nError(f"{ctx}: message text must be a string")
    if text == "":
        raise I18nError(f"{ctx}: message text must not be empty")

    # Verify balanced, valid {name} placeholders with no stray braces.
    i = 0
    n = len(text)
    used: set[str] = set()
    while i < n:
        ch = text[i]
        if ch == "{":
            end = text.find("}", i + 1)
            if end == -1:
                raise I18nError(f"{ctx}: unmatched '{{' in {text!r}")
            name = text[i + 1 : end]
            if not IDENT_RE.match(name):
                raise I18nError(f"{ctx}: invalid placeholder '{{{name}}}' in {text!r}")
            used.add(name)
            i = end + 1
        elif ch == "}":
            raise I18nError(f"{ctx}: unmatched '}}' in {text!r}")
        else:
            i += 1

    declared_names = {a["name"] for a in declared_args}
    unknown = sorted(used - declared_names)
    if unknown:
        raise I18nError(f"{ctx}: unknown placeholder(s) {unknown} not declared in args {sorted(declared_names)}")
    unused = sorted(declared_names - used)
    if unused:
        raise I18nError(f"{ctx}: declared arg(s) {unused} not referenced in {text!r}")


def validate_args(raw_args: Any, ctx: str) -> list[dict[str, str]]:
    if raw_args is None:
        return []
    if not isinstance(raw_args, list):
        raise I18nError(f"{ctx}: args must be a list")
    out: list[dict[str, str]] = []
    seen: set[str] = set()
    for idx, arg in enumerate(raw_args):
        if not isinstance(arg, dict):
            raise I18nError(f"{ctx}: args[{idx}] must be an object")
        extra = set(arg.keys()) - {"name", "type"}
        if extra:
            raise I18nError(f"{ctx}: args[{idx}] has unknown fields {sorted(extra)}")
        name = arg.get("name")
        typ = arg.get("type")
        if not isinstance(name, str) or not IDENT_RE.match(name):
            raise I18nError(f"{ctx}: args[{idx}].name must be a valid identifier, got {name!r}")
        if name in seen:
            raise I18nError(f"{ctx}: duplicate arg name {name!r}")
        if typ not in VALID_ARG_TYPES:
            raise I18nError(f"{ctx}: args[{idx}].type must be 'int' or 'string', got {typ!r}")
        seen.add(name)
        out.append({"name": name, "type": typ})
    return out


def validate_en_entry(bucket: str, key: str, entry: Any, en_plural_cats: list[str]) -> dict[str, Any]:
    ctx = f"i18n/{bucket}/en.json[{key}]"
    if not isinstance(entry, dict):
        raise I18nError(f"{ctx}: entry must be an object")

    bad_plural = set(entry.keys()) & FORBIDDEN_PLURAL_KEYS
    if bad_plural:
        raise I18nError(f"{ctx}: multi-variable or unsupported plural field(s) {sorted(bad_plural)}")

    allowed_fields = {"text", "args", "pluralBy", "forms"}
    if bucket == "ios":
        allowed_fields |= {"table", "override"}
    extra = set(entry.keys()) - allowed_fields
    if extra:
        raise I18nError(f"{ctx}: unknown field(s) {sorted(extra)}")

    args = validate_args(entry.get("args"), ctx)
    has_text = "text" in entry
    has_plural_by = "pluralBy" in entry
    has_forms = "forms" in entry

    if has_text and (has_plural_by or has_forms):
        raise I18nError(f"{ctx}: cannot mix 'text' with 'pluralBy'/'forms'")
    if not has_text and not (has_plural_by and has_forms):
        raise I18nError(f"{ctx}: must specify either 'text' or both 'pluralBy' and 'forms'")

    table = "IOS"
    override = False
    if bucket == "ios":
        table = entry.get("table", "IOS")
        if table not in VALID_IOS_TABLES:
            raise I18nError(f"{ctx}: invalid table {table!r} (expected one of {sorted(VALID_IOS_TABLES)})")
        override = entry.get("override", False)
        if not isinstance(override, bool):
            raise I18nError(f"{ctx}: override must be a boolean")
        if table == "InfoPlist" and has_plural_by:
            raise I18nError(f"{ctx}: InfoPlist entries cannot be plurals")

    if has_text:
        text = entry["text"]
        extract_and_check_placeholders(text, args, ctx)
        norm: dict[str, Any] = {"text": text}
        if args:
            norm["args"] = args
        if bucket == "ios":
            if table != "IOS":
                norm["table"] = table
            if override:
                norm["override"] = True
        return norm

    # Single-integer pluralBy entry
    plural_by = entry["pluralBy"]
    if not isinstance(plural_by, str) or not IDENT_RE.match(plural_by):
        raise I18nError(f"{ctx}: pluralBy must be a single integer arg name (multi-variable plurals are rejected), got {plural_by!r}")
    arg_map = {a["name"]: a["type"] for a in args}
    if plural_by not in arg_map:
        raise I18nError(f"{ctx}: pluralBy {plural_by!r} is not declared in args")
    if arg_map[plural_by] != "int":
        raise I18nError(f"{ctx}: pluralBy {plural_by!r} must have type 'int', got {arg_map[plural_by]!r}")

    forms = entry["forms"]
    if not isinstance(forms, dict):
        raise I18nError(f"{ctx}: forms must be an object mapping CLDR categories to strings")
    if "other" not in forms:
        raise I18nError(f"{ctx}: plural forms must include 'other'")
    expected_cats = set(en_plural_cats)
    if set(forms.keys()) != expected_cats:
        raise I18nError(f"{ctx}: plural forms {sorted(forms.keys())} must match en pluralCategories {sorted(expected_cats)}")
    for cat, val in forms.items():
        if not isinstance(val, str):
            raise I18nError(f"{ctx}: nested or non-string plural form for {cat!r} is not allowed")
        extract_and_check_placeholders(val, args, f"{ctx}.forms.{cat}")

    norm = {"args": args, "pluralBy": plural_by, "forms": forms}
    if bucket == "ios":
        if table != "IOS":
            norm["table"] = table
        if override:
            norm["override"] = True
    return norm


def validate_localized_entry(
    bucket: str,
    locale: dict[str, Any],
    key: str,
    entry: Any,
    en_entry: dict[str, Any],
    *,
    strict_fingerprint: bool,
    warnings: list[str],
) -> dict[str, Any]:
    code = locale["code"]
    ctx = f"i18n/{bucket}/{code}.json[{key}]"
    if not isinstance(entry, dict):
        raise I18nError(f"{ctx}: entry must be an object")

    bad_plural = set(entry.keys()) & FORBIDDEN_PLURAL_KEYS
    if bad_plural:
        raise I18nError(f"{ctx}: multi-variable or unsupported plural field(s) {sorted(bad_plural)}")

    allowed_fields = {"text", "forms", "reviewedSource", "args", "pluralBy"}
    if bucket == "ios":
        allowed_fields |= {"table", "override"}
    extra = set(entry.keys()) - allowed_fields
    if extra:
        raise I18nError(f"{ctx}: unknown field(s) {sorted(extra)}")

    args = en_entry.get("args", [])
    if "args" in entry and validate_args(entry["args"], ctx) != args:
        raise I18nError(f"{ctx}: args must match en.json exactly")
    if "pluralBy" in entry and entry["pluralBy"] != en_entry.get("pluralBy"):
        raise I18nError(f"{ctx}: pluralBy must match en.json exactly")
    if bucket == "ios":
        if "table" in entry and entry["table"] != en_entry.get("table", "IOS"):
            raise I18nError(f"{ctx}: table must match en.json exactly")
        if "override" in entry and entry["override"] != en_entry.get("override", False):
            raise I18nError(f"{ctx}: override must match en.json exactly")

    expected_fp = compute_source_fingerprint(en_entry)
    got_fp = entry.get("reviewedSource")
    if not isinstance(got_fp, str) or not FINGERPRINT_RE.match(got_fp):
        msg = f"{ctx}: missing or invalid reviewedSource (expected {expected_fp})"
        if strict_fingerprint:
            raise I18nError(msg)
        warnings.append(f"warning: {msg}")
    elif got_fp != expected_fp:
        msg = f"{ctx}: stale reviewedSource {got_fp} (current en source is {expected_fp})"
        if strict_fingerprint:
            raise I18nError(msg)
        warnings.append(f"warning: {msg}")

    if "text" in en_entry:
        if "forms" in entry or "text" not in entry:
            raise I18nError(f"{ctx}: must be a plain 'text' entry matching en.json")
        extract_and_check_placeholders(entry["text"], args, ctx)
        return {"text": entry["text"], "reviewedSource": got_fp}

    if "text" in entry or "forms" not in entry:
        raise I18nError(f"{ctx}: must be a plural 'forms' entry matching en.json")
    forms = entry["forms"]
    if not isinstance(forms, dict):
        raise I18nError(f"{ctx}: forms must be an object")
    if "other" not in forms:
        raise I18nError(f"{ctx}: plural forms must include 'other'")
    expected_cats = set(locale["pluralCategories"])
    if set(forms.keys()) != expected_cats:
        raise I18nError(
            f"{ctx}: plural forms {sorted(forms.keys())} must match {code} pluralCategories {sorted(expected_cats)}"
        )
    for cat, val in forms.items():
        if not isinstance(val, str):
            raise I18nError(f"{ctx}: nested or non-string plural form for {cat!r} is not allowed")
        extract_and_check_placeholders(val, args, f"{ctx}.forms.{cat}")
    return {"forms": forms, "reviewedSource": got_fp}


def load_and_validate_sources(
    root: Path,
    locales: list[dict[str, Any]],
    *,
    strict_fingerprint: bool,
) -> tuple[dict[str, dict[str, dict[str, Any]]], list[str]]:
    locale_by_code = {l["code"]: l for l in locales}
    en_locale = locale_by_code["en"]
    sources: dict[str, dict[str, dict[str, Any]]] = {}
    warnings: list[str] = []

    for bucket in BUCKETS:
        bdir = root / "i18n" / bucket
        if not bdir.is_dir():
            raise I18nError(f"missing source bucket directory: {bdir}")

        enabled_codes = [l["code"] for l in locales if bucket in l["enabledScopes"]]
        if "en" not in enabled_codes:
            raise I18nError(f"bucket {bucket!r} must be enabled for 'en'")

        actual_files = {p.stem for p in bdir.glob("*.json") if p.is_file()}
        unexpected = sorted(actual_files - set(enabled_codes))
        if unexpected:
            raise I18nError(
                f"i18n/{bucket}/ contains unregistered or disabled locale file(s): "
                f"{[f'{c}.json' for c in unexpected]}"
            )
        missing = sorted(set(enabled_codes) - actual_files)
        if missing:
            raise I18nError(
                f"i18n/{bucket}/ is missing enabled locale file(s): {[f'{c}.json' for c in missing]}"
            )

        bucket_data: dict[str, dict[str, Any]] = {}

        # Load and validate English first (canonical structure & fingerprints).
        en_path = bdir / "en.json"
        en_doc = load_json_file(en_path)
        _validate_bucket_doc_header(en_path, en_doc, bucket, "en")
        en_messages: dict[str, Any] = {}
        for key, entry in en_doc["messages"].items():
            en_messages[key] = validate_en_entry(bucket, key, entry, en_locale["pluralCategories"])
        bucket_data["en"] = en_messages

        en_keys = set(en_messages.keys())
        for code in enabled_codes:
            if code == "en":
                continue
            loc = locale_by_code[code]
            lpath = bdir / f"{code}.json"
            ldoc = load_json_file(lpath)
            _validate_bucket_doc_header(lpath, ldoc, bucket, code)
            lkeys = set(ldoc["messages"].keys())
            if lkeys != en_keys:
                missing_k = sorted(en_keys - lkeys)
                extra_k = sorted(lkeys - en_keys)
                parts = []
                if missing_k:
                    parts.append(f"missing={missing_k[:10]}")
                if extra_k:
                    parts.append(f"extra={extra_k[:10]}")
                raise I18nError(f"i18n/{bucket}/{code}.json key set mismatch vs en.json: {', '.join(parts)}")
            validated: dict[str, Any] = {}
            for key, entry in ldoc["messages"].items():
                validated[key] = validate_localized_entry(
                    bucket,
                    loc,
                    key,
                    entry,
                    en_messages[key],
                    strict_fingerprint=strict_fingerprint,
                    warnings=warnings,
                )
            bucket_data[code] = validated

        sources[bucket] = bucket_data

    # Cross-bucket key disjointness + explicit iOS override check.
    disjoint_buckets = ("protocol", "mobile", "android", "desktop-web", "desktop-native")
    owner_of: dict[str, str] = {}
    for bucket in disjoint_buckets:
        for key in sorted(sources[bucket]["en"].keys()):
            if key in owner_of:
                raise I18nError(f"duplicate key {key!r} across buckets {owner_of[key]!r} and {bucket!r}")
            owner_of[key] = bucket

    mobile_keys = set(sources["mobile"]["en"].keys())
    for key, entry in sorted(sources["ios"]["en"].items()):
        is_override = bool(entry.get("override", False))
        if key in owner_of and owner_of[key] != "mobile":
            raise I18nError(f"duplicate key {key!r} across buckets {owner_of[key]!r} and 'ios'")
        if key in mobile_keys and not is_override:
            raise I18nError(
                f"duplicate key {key!r} across buckets 'mobile' and 'ios' without explicit override: true"
            )
        if is_override and key not in mobile_keys:
            raise I18nError(f"i18n/ios/en.json[{key}]: stale override: true (key not present in mobile)")

    return sources, warnings


def _validate_bucket_doc_header(path: Path, doc: Any, bucket: str, code: str) -> None:
    if not isinstance(doc, dict):
        raise I18nError(f"{path}: root must be an object")
    extra = set(doc.keys()) - {"schemaVersion", "bucket", "locale", "messages"}
    if extra:
        raise I18nError(f"{path}: unknown top-level field(s): {sorted(extra)}")
    if doc.get("schemaVersion") != 1:
        raise I18nError(f"{path}: schemaVersion must be 1")
    if doc.get("bucket") != bucket:
        raise I18nError(f"{path}: bucket must be {bucket!r}, got {doc.get('bucket')!r}")
    if doc.get("locale") != code:
        raise I18nError(f"{path}: locale must be {code!r}, got {doc.get('locale')!r}")
    if not isinstance(doc.get("messages"), dict):
        raise I18nError(f"{path}: messages must be an object")


def _split_segments(text: str) -> list[tuple[bool, str]]:
    """Split text into (is_placeholder, content) segments."""
    segments: list[tuple[bool, str]] = []
    pos = 0
    for m in PLACEHOLDER_RE.finditer(text):
        if m.start() > pos:
            segments.append((False, text[pos : m.start()]))
        segments.append((True, m.group(1)))
        pos = m.end()
    if pos < len(text):
        segments.append((False, text[pos:]))
    return segments


def format_android_text(text: str, args: list[dict[str, str]]) -> str:
    has_args = bool(args)
    index_map = {a["name"]: (i + 1, a["type"]) for i, a in enumerate(args)}
    out_parts: list[str] = []
    for is_ph, seg in _split_segments(text):
        if is_ph:
            idx, typ = index_map[seg]
            out_parts.append(f"%{idx}${'d' if typ == 'int' else 's'}")
        else:
            s = seg
            if has_args:
                s = s.replace("%", "%%")
            s = (
                s.replace("\\", "\\\\")
                .replace("\n", "\\n")
                .replace("\t", "\\t")
                .replace("'", "\\'")
                .replace('"', '\\"')
            )
            out_parts.append(s)
    result = "".join(out_parts)
    if result.startswith(("@", "?")):
        result = "\\" + result
    return xml_escape(result)


def format_ios_text(text: str, args: list[dict[str, str]]) -> str:
    has_args = bool(args)
    index_map = {a["name"]: (i + 1, a["type"]) for i, a in enumerate(args)}
    out_parts: list[str] = []
    for is_ph, seg in _split_segments(text):
        if is_ph:
            idx, typ = index_map[seg]
            out_parts.append(f"%{idx}${'ld' if typ == 'int' else '@'}")
        else:
            s = seg.replace("%", "%%") if has_args else seg
            out_parts.append(s)
    return "".join(out_parts)


def ios_strings_literal(s: str) -> str:
    return (
        '"'
        + s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t")
        + '"'
    )


def render_android_xml(bucket: str, locale_code: str, en_msgs: dict[str, Any], loc_msgs: dict[str, Any]) -> str:
    lines = [
        '<?xml version="1.0" encoding="utf-8"?>',
        f"<!-- Generated by tools/i18n/gen.py from i18n/{bucket}/{locale_code}.json — do not edit manually. -->",
        "<resources>",
    ]
    plain_keys = sorted(k for k, e in en_msgs.items() if "text" in e)
    plural_keys = sorted(k for k, e in en_msgs.items() if "pluralBy" in e)

    for key in plain_keys:
        args = en_msgs[key].get("args", [])
        val = format_android_text(loc_msgs[key]["text"], args)
        lines.append(f'    <string name="{xml_escape(key)}">{val}</string>')

    for key in plural_keys:
        args = en_msgs[key]["args"]
        forms = loc_msgs[key]["forms"]
        lines.append(f'    <plurals name="{xml_escape(key)}">')
        for cat in VALID_PLURAL_CATEGORIES:
            if cat in forms:
                val = format_android_text(forms[cat], args)
                lines.append(f'        <item quantity="{cat}">{val}</item>')
        lines.append("    </plurals>")

    lines.append("</resources>")
    return "\n".join(lines) + "\n"


def render_ios_localizable(
    locale: dict[str, Any],
    en_msgs: dict[str, Any],
    loc_msgs: dict[str, Any],
) -> tuple[str, str]:
    code = locale["code"]
    android_dir = locale["androidDir"]
    # Keep exact compatibility with tools/ios/gen-strings.py --check for locales
    # that also have Android resources enabled during P1A.
    if "android" in locale["enabledScopes"]:
        strings_header = (
            f"/* 由 tools/ios/gen-strings.py 从 apps/android/app/src/main/res/{android_dir}/strings.xml 生成——不要手改。 */\n"
        )
        dict_header = (
            f"<!-- 由 tools/ios/gen-strings.py 从 apps/android/app/src/main/res/{android_dir}/strings.xml 生成——不要手改。 -->\n"
        )
    else:
        strings_header = (
            f"/* Generated by tools/i18n/gen.py from i18n/mobile/{code}.json — do not edit manually. */\n"
        )
        dict_header = (
            f"<!-- Generated by tools/i18n/gen.py from i18n/mobile/{code}.json — do not edit manually. -->\n"
        )

    strings_lines = [strings_header]
    plural_blocks: list[str] = []

    for key in sorted(k for k, e in en_msgs.items() if "text" in e):
        args = en_msgs[key].get("args", [])
        val = format_ios_text(loc_msgs[key]["text"], args)
        strings_lines.append(f"{ios_strings_literal(key)} = {ios_strings_literal(val)};\n")

    for key in sorted(k for k, e in en_msgs.items() if "pluralBy" in e):
        args = en_msgs[key]["args"]
        plural_by = en_msgs[key]["pluralBy"]
        plural_idx = next(i + 1 for i, a in enumerate(args) if a["name"] == plural_by)
        format_key = "%#@n@" if plural_idx == 1 else f"%{plural_idx}$#@n@"
        forms = loc_msgs[key]["forms"]
        block = [
            f"\t<key>{xml_escape(key)}</key>\n\t<dict>\n",
            "\t\t<key>NSStringLocalizedFormatKey</key>\n",
            f"\t\t<string>{format_key}</string>\n",
            "\t\t<key>n</key>\n\t\t<dict>\n",
            "\t\t\t<key>NSStringFormatSpecTypeKey</key>\n",
            "\t\t\t<string>NSStringPluralRuleType</string>\n",
            "\t\t\t<key>NSStringFormatValueTypeKey</key>\n",
            "\t\t\t<string>ld</string>\n",
        ]
        for cat in VALID_PLURAL_CATEGORIES:
            if cat in forms:
                val = format_ios_text(forms[cat], args)
                block.append(f"\t\t\t<key>{cat}</key>\n\t\t\t<string>{xml_escape(val)}</string>\n")
        block.append("\t\t</dict>\n\t</dict>\n")
        plural_blocks.append("".join(block))

    dict_xml = (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        + dict_header
        + "<plist version=\"1.0\">\n<dict>\n"
        + "".join(plural_blocks)
        + "</dict>\n</plist>\n"
    )
    return "".join(strings_lines), dict_xml


def render_ios_table_strings(
    code: str,
    table: str,
    en_msgs: dict[str, Any],
    loc_msgs: dict[str, Any],
) -> str:
    lines = [
        f"/* Generated by tools/i18n/gen.py from i18n/ios/{code}.json — do not edit manually. */\n"
    ]
    for key in sorted(en_msgs.keys()):
        if en_msgs[key].get("table", "IOS") != table:
            continue
        args = en_msgs[key].get("args", [])
        val = format_ios_text(loc_msgs[key]["text"], args)
        lines.append(f"{ios_strings_literal(key)} = {ios_strings_literal(val)};\n")
    return "".join(lines)


def render_flat_json(en_msgs: dict[str, Any], loc_msgs: dict[str, Any]) -> str:
    out: dict[str, Any] = {}
    for key in sorted(en_msgs.keys()):
        en_entry = en_msgs[key]
        if "text" in en_entry:
            out[key] = loc_msgs[key]["text"]
        else:
            out[key] = {
                "pluralBy": en_entry["pluralBy"],
                "forms": {
                    cat: loc_msgs[key]["forms"][cat]
                    for cat in VALID_PLURAL_CATEGORIES
                    if cat in loc_msgs[key]["forms"]
                },
            }
    return json.dumps(out, ensure_ascii=False, indent=2) + "\n"


def render_desktop_web_json(
    en_web: dict[str, Any],
    loc_web: dict[str, Any],
    en_native: dict[str, Any],
    loc_native: dict[str, Any],
) -> str:
    merged_en = {**en_web, **en_native}
    merged_loc = {**loc_web, **loc_native}
    return render_flat_json(merged_en, merged_loc)


def build_outputs(
    root: Path,
    locales: list[dict[str, Any]],
    sources: dict[str, dict[str, dict[str, Any]]],
) -> dict[Path, bytes]:
    outputs: dict[Path, bytes] = {}

    def put(rel: str, text: str) -> None:
        outputs[root / rel] = text.encode("utf-8")

    # 1. Protocol JSON -> assets/i18n + Android/iOS byte-identical copies
    for loc in locales:
        code = loc["code"]
        stem = loc["legacyFileStem"]
        if "protocol" not in loc["enabledScopes"]:
            continue
        rendered = render_flat_json(sources["protocol"]["en"], sources["protocol"][code])
        put(f"assets/i18n/{stem}.json", rendered)
        put(f"apps/android/app/src/main/assets/i18n/{stem}.json", rendered)
        put(f"apps/ios/PPass/Resources/i18n/{stem}.json", rendered)

    # 2. Android XML (only locales with both mobile and android enabled)
    for loc in locales:
        code = loc["code"]
        adir = loc["androidDir"]
        scopes = set(loc["enabledScopes"])
        if {"mobile", "android"} <= scopes:
            put(
                f"apps/android/app/src/main/res/{adir}/strings.xml",
                render_android_xml("mobile", code, sources["mobile"]["en"], sources["mobile"][code]),
            )
            put(
                f"apps/android/app/src/main/res/{adir}/strings_android_only.xml",
                render_android_xml("android", code, sources["android"]["en"], sources["android"][code]),
            )

    # 3. iOS .lproj tables (only locales with both mobile and ios enabled)
    for loc in locales:
        code = loc["code"]
        lproj = loc["iosLproj"]
        scopes = set(loc["enabledScopes"])
        if {"mobile", "ios"} <= scopes:
            loc_str, loc_dict = render_ios_localizable(
                loc, sources["mobile"]["en"], sources["mobile"][code]
            )
            put(f"apps/ios/PPass/Resources/{lproj}/Localizable.strings", loc_str)
            put(f"apps/ios/PPass/Resources/{lproj}/Localizable.stringsdict", loc_dict)
            put(
                f"apps/ios/PPass/Resources/{lproj}/IOS.strings",
                render_ios_table_strings(code, "IOS", sources["ios"]["en"], sources["ios"][code]),
            )
            put(
                f"apps/ios/PPass/Resources/{lproj}/InfoPlist.strings",
                render_ios_table_strings(code, "InfoPlist", sources["ios"]["en"], sources["ios"][code]),
            )

    # 4. Desktop Web JSON (merged desktop-web + desktop-native; never include_str!'d by Rust)
    for loc in locales:
        code = loc["code"]
        stem = loc["legacyFileStem"]
        if "desktop-web" not in loc["enabledScopes"]:
            continue
        if code not in sources["desktop-native"]:
            raise I18nError(
                f"locale {code!r} enables 'desktop-web' but not 'desktop-native'"
            )
        put(
            f"apps/desktop/src/i18n/{stem}.json",
            render_desktop_web_json(
                sources["desktop-web"]["en"],
                sources["desktop-web"][code],
                sources["desktop-native"]["en"],
                sources["desktop-native"][code],
            ),
        )

    # 5. Desktop Native JSON (sole Rust-embedded desktop copy)
    for loc in locales:
        code = loc["code"]
        stem = loc["legacyFileStem"]
        if "desktop-native" not in loc["enabledScopes"]:
            continue
        put(
            f"crates/diag/generated/desktop-native/{stem}.json",
            render_flat_json(sources["desktop-native"]["en"], sources["desktop-native"][code]),
        )

    return outputs


def find_existing_managed_files(root: Path) -> set[Path]:
    managed: set[Path] = set()
    for rel_dir in (
        "assets/i18n",
        "apps/android/app/src/main/assets/i18n",
        "apps/ios/PPass/Resources/i18n",
        "apps/desktop/src/i18n",
        "crates/diag/generated/desktop-native",
    ):
        d = root / rel_dir
        if d.is_dir():
            for p in d.glob("*.json"):
                if p.is_file():
                    managed.add(p)

    res_dir = root / "apps/android/app/src/main/res"
    if res_dir.is_dir():
        for d in res_dir.glob("values*"):
            if not d.is_dir():
                continue
            for name in ("strings.xml", "strings_android_only.xml"):
                p = d / name
                if p.is_file():
                    managed.add(p)

    ios_res_dir = root / "apps/ios/PPass/Resources"
    if ios_res_dir.is_dir():
        for d in ios_res_dir.glob("*.lproj"):
            if not d.is_dir():
                continue
            for name in (
                "Localizable.strings",
                "Localizable.stringsdict",
                "IOS.strings",
                "InfoPlist.strings",
            ):
                p = d / name
                if p.is_file():
                    managed.add(p)

    return managed


def run(root: Path, *, check: bool) -> tuple[int, list[str]]:
    _, locales = validate_registry(root)
    sources, warnings = load_and_validate_sources(
        root, locales, strict_fingerprint=check
    )
    outputs = build_outputs(root, locales, sources)
    existing = find_existing_managed_files(root)
    orphans = sorted(existing - set(outputs.keys()))

    if check:
        problems: list[str] = []
        for path, expected_bytes in sorted(outputs.items()):
            rel = path.relative_to(root).as_posix()
            if not path.is_file():
                problems.append(f"missing generated file: {rel}")
            elif path.read_bytes() != expected_bytes:
                problems.append(f"drifted generated file: {rel}")
        for orphan in orphans:
            rel = orphan.relative_to(root).as_posix()
            problems.append(f"orphan generated file: {rel}")
        if problems:
            return 1, problems
        return 0, [f"ok: i18n check passed ({len(outputs)} generated files in sync, 0 orphans)"]

    wrote = 0
    for path, expected_bytes in sorted(outputs.items()):
        if path.is_file() and path.read_bytes() == expected_bytes:
            continue
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(expected_bytes)
        wrote += 1

    removed = 0
    for orphan in orphans:
        orphan.unlink()
        removed += 1

    messages = warnings + [f"ok: i18n generated (wrote={wrote}, unchanged={len(outputs) - wrote}, removed={removed})"]
    return 0, messages


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Deterministic offline i18n generator")
    parser.add_argument("--root", type=Path, default=REPO_ROOT, help="Repository root")
    parser.add_argument("--check", action="store_true", help="Verify outputs match sources with no orphans or stale reviewedSource")
    args = parser.parse_args(argv)

    try:
        code, messages = run(args.root.resolve(), check=args.check)
    except I18nError as exc:
        print(f"✗ i18n error: {exc}", file=sys.stderr)
        return 1

    stream = sys.stdout if code == 0 else sys.stderr
    for msg in messages:
        target = sys.stderr if msg.startswith("warning:") else stream
        print(msg, file=target)
    return code


if __name__ == "__main__":
    sys.exit(main())
