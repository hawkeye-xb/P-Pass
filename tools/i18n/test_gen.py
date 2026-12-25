#!/usr/bin/env python3
"""Golden and counter-proof unit tests for tools/i18n/gen.py."""
from __future__ import annotations

import json
import os
import plistlib
import sys
import tempfile
import time
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gen  # noqa: E402


def _write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def _make_minimal_registry(extra_locale_fields: dict | None = None) -> dict:
    en_entry = {
        "code": "en",
        "nativeName": "English",
        "bcp47": "en",
        "legacyAliases": [],
        "legacyFileStem": "en",
        "androidDir": "values",
        "iosLproj": "en.lproj",
        "nsis": "English",
        "pluralCategories": ["one", "other"],
        "scriptGuard": "no-han-no-cjk-punct",
        "direction": "ltr",
        "enabledScopes": list(gen.BUCKETS),
    }
    if extra_locale_fields:
        en_entry.update(extra_locale_fields)
    zh_entry = {
        "code": "zh-Hans",
        "nativeName": "简体中文",
        "bcp47": "zh-Hans",
        "legacyAliases": ["zh"],
        "legacyFileStem": "zh",
        "androidDir": "values-zh",
        "iosLproj": "zh-Hans.lproj",
        "nsis": "SimpChinese",
        "pluralCategories": ["other"],
        "scriptGuard": "none",
        "direction": "ltr",
        "enabledScopes": list(gen.BUCKETS),
    }
    return {
        "schemaVersion": 1,
        "defaultLocale": "en",
        "unsupportedScriptFallback": "en",
        "explicitDefaultFallbackTags": ["zh-Hant", "zh-TW", "zh-HK"],
        "locales": [en_entry, zh_entry],
    }


def _make_minimal_repo(root: Path) -> None:
    _write_json(root / "i18n/locales.json", _make_minimal_registry())

    proto_en = {"err.sample": {"text": "Sample error"}}
    mob_en = {
        "hello": {"text": "Hello"},
        "reorder_repeat": {
            "args": [
                {"name": "first", "type": "string"},
                {"name": "count", "type": "int"},
            ],
            "pluralBy": None,
            "text": "{count} item(s) in {first}; confirm {count}?",
        },
        "selected_summary": {
            "args": [
                {"name": "selected", "type": "int"},
                {"name": "total", "type": "int"},
                {"name": "size", "type": "string"},
            ],
            "pluralBy": "selected",
            "forms": {
                "one": "Selected {selected} of {total} photo · {size}",
                "other": "Selected {selected} of {total} photos · {size}",
            },
        },
        "second_arg_plural": {
            "args": [
                {"name": "album", "type": "string"},
                {"name": "count", "type": "int"},
            ],
            "pluralBy": "count",
            "forms": {
                "one": "{album} has {count} photo",
                "other": "{album} has {count} photos",
            },
        },
        "android_escapes": {
            "text": "@who? It's \"100%\" A&B <C>\nLine 2\\end",
        },
        "pct_with_arg": {
            "args": [{"name": "pct", "type": "int"}],
            "text": "Loading {pct}%",
        },
    }
    # Remove explicit None pluralBy on plain string entries
    mob_en["reorder_repeat"].pop("pluralBy")

    and_en = {"only_android": {"text": "Android only"}}
    ios_en = {
        "only_ios": {"text": "iOS only"},
        "hello": {"text": "Hello iOS", "override": True},
        "NSCameraUsageDescription": {"text": "Camera access", "table": "InfoPlist"},
    }
    dw_en = {
        "ui.web_title": {"text": "Web title"},
        "ui.web_plural": {
            "args": [{"name": "count", "type": "int"}],
            "pluralBy": "count",
            "forms": {"one": "{count} device", "other": "{count} devices"},
        },
    }
    dn_en = {"ui.tray_open": {"text": "Open"}}

    buckets_en = {
        "protocol": proto_en,
        "mobile": mob_en,
        "android": and_en,
        "ios": ios_en,
        "desktop-web": dw_en,
        "desktop-native": dn_en,
    }
    for bucket, msgs in buckets_en.items():
        _write_json(
            root / f"i18n/{bucket}/en.json",
            {"schemaVersion": 1, "bucket": bucket, "locale": "en", "messages": msgs},
        )
        zh_msgs = {}
        for k, entry in msgs.items():
            fp = gen.compute_source_fingerprint(entry)
            if "text" in entry:
                if k == "reorder_repeat":
                    zh_msgs[k] = {"text": "{first} 中有 {count} 项，确认 {count}？", "reviewedSource": fp}
                elif k == "selected_summary":
                    zh_msgs[k] = {"text": "已选 {selected} / {total} · {size}", "reviewedSource": fp}
                else:
                    zh_msgs[k] = {"text": entry["text"], "reviewedSource": fp}
            else:
                zh_msgs[k] = {"forms": {"other": entry["forms"]["other"]}, "reviewedSource": fp}
        _write_json(
            root / f"i18n/{bucket}/zh-Hans.json",
            {"schemaVersion": 1, "bucket": bucket, "locale": "zh-Hans", "messages": zh_msgs},
        )


class GenI18nTests(unittest.TestCase):
    def test_golden_outputs_and_idempotency(self) -> None:
        with tempfile.TemporaryDirectory(prefix="i18n_gen_") as td:
            root = Path(td)
            _make_minimal_repo(root)

            code, msgs = gen.run(root, check=False)
            self.assertEqual(code, 0, msgs)

            # Android XML round-trip & escaping checks
            en_xml_path = root / "apps/android/app/src/main/res/values/strings.xml"
            zh_xml_path = root / "apps/android/app/src/main/res/values-zh/strings.xml"
            en_root = ET.parse(en_xml_path).getroot()
            zh_root = ET.parse(zh_xml_path).getroot()

            en_strings = {el.get("name"): el.text for el in en_root.findall("string")}
            zh_strings = {el.get("name"): el.text for el in zh_root.findall("string")}

            # Reordering and repeated reference
            self.assertEqual(en_strings["reorder_repeat"], "%2$d item(s) in %1$s; confirm %2$d?")
            self.assertEqual(zh_strings["reorder_repeat"], "%1$s 中有 %2$d 项，确认 %2$d？")

            # Escaping: leading @, ', ", literal % (no args stays single %), &, <, >, \n, \
            self.assertEqual(
                en_strings["android_escapes"],
                r'\@who? It\'s \"100%\" A&B <C>\nLine 2\\end',
            )
            self.assertEqual(en_strings["pct_with_arg"], "Loading %1$d%%")

            # Multi-arg single-integer plural: selected=1, total=5 slot alignment
            plurals_en = {
                el.get("name"): {it.get("quantity"): it.text for it in el.findall("item")}
                for el in en_root.findall("plurals")
            }
            self.assertEqual(
                plurals_en["selected_summary"]["one"],
                "Selected %1$d of %2$d photo · %3$s",
            )
            self.assertEqual(
                plurals_en["selected_summary"]["other"],
                "Selected %1$d of %2$d photos · %3$s",
            )
            # Simulated formatting check with selected=1 != total=5
            rendered_one = (
                plurals_en["selected_summary"]["one"]
                .replace("%1$d", "1")
                .replace("%2$d", "5")
                .replace("%3$s", "12 MB")
            )
            self.assertEqual(rendered_one, "Selected 1 of 5 photo · 12 MB")

            # iOS .strings & .stringsdict golden check
            en_loc_str = (root / "apps/ios/PPass/Resources/en.lproj/Localizable.strings").read_text("utf-8")
            self.assertIn('"reorder_repeat" = "%2$ld item(s) in %1$@; confirm %2$ld?";', en_loc_str)
            self.assertIn('"pct_with_arg" = "Loading %1$ld%%";', en_loc_str)
            self.assertIn(r'"android_escapes" = "@who? It' + "'" + r's \"100%\" A&B <C>\nLine 2\\end";', en_loc_str)

            en_sd = plistlib.loads(
                (root / "apps/ios/PPass/Resources/en.lproj/Localizable.stringsdict").read_bytes()
            )
            self.assertEqual(en_sd["selected_summary"]["NSStringLocalizedFormatKey"], "%#@n@")
            self.assertEqual(en_sd["selected_summary"]["n"]["NSStringFormatValueTypeKey"], "ld")
            self.assertEqual(
                en_sd["selected_summary"]["n"]["one"],
                "Selected %1$ld of %2$ld photo · %3$@",
            )
            # Plural on arg #2 uses %2$#@n@
            self.assertEqual(en_sd["second_arg_plural"]["NSStringLocalizedFormatKey"], "%2$#@n@")
            self.assertEqual(en_sd["second_arg_plural"]["n"]["one"], "%1$@ has %2$ld photo")

            # InfoPlist.strings separated from IOS.strings
            info_str = (root / "apps/ios/PPass/Resources/en.lproj/InfoPlist.strings").read_text("utf-8")
            ios_str = (root / "apps/ios/PPass/Resources/en.lproj/IOS.strings").read_text("utf-8")
            self.assertIn("NSCameraUsageDescription", info_str)
            self.assertNotIn("NSCameraUsageDescription", ios_str)
            self.assertIn('"hello" = "Hello iOS";', ios_str)

            # Desktop Web JSON merges desktop-web + desktop-native; Desktop Native stays isolated
            desk_web = json.loads((root / "apps/desktop/src/i18n/en.json").read_text("utf-8"))
            self.assertEqual(desk_web["ui.web_title"], "Web title")
            self.assertEqual(desk_web["ui.tray_open"], "Open")
            self.assertEqual(
                desk_web["ui.web_plural"],
                {"pluralBy": "count", "forms": {"one": "{count} device", "other": "{count} devices"}},
            )
            desk_native = json.loads((root / "crates/diag/generated/desktop-native/en.json").read_text("utf-8"))
            self.assertEqual(desk_native, {"ui.tray_open": "Open"})

            # Check passes cleanly
            check_code, _ = gen.run(root, check=True)
            self.assertEqual(check_code, 0)

            # Idempotency: second write run does not touch mtime of unchanged files
            before_ns = en_xml_path.stat().st_mtime_ns
            time.sleep(0.02)
            code2, msgs2 = gen.run(root, check=False)
            self.assertEqual(code2, 0)
            self.assertIn("wrote=0", msgs2[-1])
            self.assertEqual(en_xml_path.stat().st_mtime_ns, before_ns)

    def test_rejects_multi_variable_plurals(self) -> None:
        cases = [
            ("list pluralBy", {"args": [{"name": "a", "type": "int"}, {"name": "b", "type": "int"}], "pluralBy": ["a", "b"], "forms": {"one": "{a} {b}", "other": "{a} {b}"}}),
            ("extra pluralVars", {"args": [{"name": "a", "type": "int"}], "pluralBy": "a", "pluralVars": ["a"], "forms": {"one": "{a}", "other": "{a}"}}),
            ("nested plural form", {"args": [{"name": "a", "type": "int"}], "pluralBy": "a", "forms": {"one": {"x": "{a}"}, "other": "{a}"}}),
            ("string pluralBy", {"args": [{"name": "a", "type": "string"}], "pluralBy": "a", "forms": {"one": "{a}", "other": "{a}"}}),
            ("undeclared pluralBy", {"args": [{"name": "a", "type": "int"}], "pluralBy": "missing", "forms": {"one": "{a}", "other": "{a}"}}),
        ]
        for label, bad_entry in cases:
            with self.subTest(label), tempfile.TemporaryDirectory() as td:
                root = Path(td)
                _make_minimal_repo(root)
                doc = json.loads((root / "i18n/mobile/en.json").read_text("utf-8"))
                doc["messages"]["bad_plural"] = bad_entry
                _write_json(root / "i18n/mobile/en.json", doc)
                with self.assertRaises(gen.I18nError):
                    gen.run(root, check=True)

    def test_rejects_unknown_placeholder_and_missing_other(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _make_minimal_repo(root)
            doc = json.loads((root / "i18n/mobile/en.json").read_text("utf-8"))
            doc["messages"]["hello"] = {"text": "Hello {unknown}"}
            _write_json(root / "i18n/mobile/en.json", doc)
            with self.assertRaisesRegex(gen.I18nError, "unknown placeholder"):
                gen.run(root, check=True)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _make_minimal_repo(root)
            doc = json.loads((root / "i18n/mobile/en.json").read_text("utf-8"))
            doc["messages"]["selected_summary"]["forms"].pop("other")
            _write_json(root / "i18n/mobile/en.json", doc)
            with self.assertRaisesRegex(gen.I18nError, "other"):
                gen.run(root, check=True)

    def test_rejects_cross_bucket_duplicates_and_stale_override(self) -> None:
        # Unmarked overlap between mobile and ios
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _make_minimal_repo(root)
            ios_en = json.loads((root / "i18n/ios/en.json").read_text("utf-8"))
            ios_en["messages"]["hello"].pop("override")
            _write_json(root / "i18n/ios/en.json", ios_en)
            with self.assertRaisesRegex(gen.I18nError, "override"):
                gen.run(root, check=True)

        # Duplicate between android and ios
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _make_minimal_repo(root)
            and_en = json.loads((root / "i18n/android/en.json").read_text("utf-8"))
            and_en["messages"]["only_ios"] = {"text": "dup"}
            _write_json(root / "i18n/android/en.json", and_en)
            and_zh = json.loads((root / "i18n/android/zh-Hans.json").read_text("utf-8"))
            and_zh["messages"]["only_ios"] = {
                "text": "dup",
                "reviewedSource": gen.compute_source_fingerprint({"text": "dup"}),
            }
            _write_json(root / "i18n/android/zh-Hans.json", and_zh)
            with self.assertRaisesRegex(gen.I18nError, "duplicate key"):
                gen.run(root, check=True)

        # Stale override: true when key not in mobile
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _make_minimal_repo(root)
            ios_en = json.loads((root / "i18n/ios/en.json").read_text("utf-8"))
            ios_en["messages"]["only_ios"]["override"] = True
            _write_json(root / "i18n/ios/en.json", ios_en)
            with self.assertRaisesRegex(gen.I18nError, "stale override"):
                gen.run(root, check=True)

    def test_rejects_non_client_registry_fields(self) -> None:
        for field in ("websiteUrl", "releaseNotesPolicy"):
            with self.subTest(field), tempfile.TemporaryDirectory() as td:
                root = Path(td)
                _make_minimal_repo(root)
                _write_json(root / "i18n/locales.json", _make_minimal_registry({field: "x"}))
                with self.assertRaisesRegex(gen.I18nError, "non-client"):
                    gen.run(root, check=True)

    def test_check_catches_drift_orphans_and_stale_reviewed_source(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _make_minimal_repo(root)
            self.assertEqual(gen.run(root, check=False)[0], 0)

            # 1. Drift detection
            target = root / "assets/i18n/en.json"
            original = target.read_text("utf-8")
            target.write_text(original.replace("Sample error", "Drifted"), encoding="utf-8")
            code, problems = gen.run(root, check=True)
            self.assertEqual(code, 1)
            self.assertTrue(any("drifted generated file: assets/i18n/en.json" in p for p in problems))
            target.write_text(original, encoding="utf-8")

            # 2. Orphan detection + cleanup on write mode
            orphan = root / "assets/i18n/fr.json"
            orphan.write_text("{}\n", encoding="utf-8")
            code, problems = gen.run(root, check=True)
            self.assertEqual(code, 1)
            self.assertTrue(any("orphan generated file: assets/i18n/fr.json" in p for p in problems))
            self.assertEqual(gen.run(root, check=False)[0], 0)
            self.assertFalse(orphan.exists())

            # 3. Stale reviewedSource caught by --check
            dw_en_path = root / "i18n/desktop-web/en.json"
            dw_en = json.loads(dw_en_path.read_text("utf-8"))
            dw_en["messages"]["ui.web_title"]["text"] = "Updated web title"
            _write_json(dw_en_path, dw_en)
            with self.assertRaisesRegex(gen.I18nError, "stale reviewedSource"):
                gen.run(root, check=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
