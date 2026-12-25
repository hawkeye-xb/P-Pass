#!/usr/bin/env python3
"""文案按端拆分（#1302 / #2467）的归属门禁：每个 key 住在对的那一份里，每个消费方都能在它实际加载的那份里查到。

    tools/check-i18n-split.py              # 检查仓库，红了 exit 1
    tools/check-i18n-split.py --self-test  # 反证：造几种放错的仓库，每种都必须红

查四件事：
  1. 跨端集合 assets/i18n（en/zh/de/ja）、桌面前端字典 apps/desktop/src/i18n（en/zh）与桌面原生字典
     crates/diag/generated/desktop-native（en/zh）：各自语言间键集一致，assets/i18n 与桌面两份均不重叠。
  2. Android：strings.xml 与 strings_android_only.xml 各自 en/zh 键集一致，两份不重叠。
  3. iOS：Swift 源码里引用的 Android key 不许住在 strings_android_only.xml。
  4. 桌面原生 Rust 消费方（crates/diag/src/lib.rs、apps/desktop/src-tauri/src/lib.rs、crates/daemon/src/main.rs）
     只嵌入 crates/diag/generated/desktop-native/{en,zh}.json（不嵌入 apps/desktop/src/i18n/），且托盘
     TRAY_ITEMS / tray_text / install_location_hint_key 与 daemon ui_text 引用的 key 都在该小表里。
"""
from __future__ import annotations

import json
import re
import shutil
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
PROTOCOL_LANGS = ("en", "zh", "de", "ja")
DESKTOP_LANGS = ("en", "zh")
RES = "apps/android/app/src/main/res"
RES_DIRS = ("values", "values-zh")
KEY_LIT = re.compile(r'"([a-z][a-z0-9_]*)"')
UI_KEY_LIT = re.compile(r'"((?:ui|err|diag)\.[a-z0-9_.]+)"')
NATIVE_HINT_KEYS = ("ui.install_location_required", "ui.install_location_required_win")


def load_json(root: Path, rel: str) -> dict:
    return json.loads((root / rel).read_text(encoding="utf-8"))


def android_keys(root: Path, res_dir: str, name: str) -> set[str]:
    p = root / RES / res_dir / name
    if not p.exists():
        return set()
    return {el.get("name") for el in ET.parse(p).getroot() if el.get("name")}


def check_parity(errors: list[str], label: str, name: str, table: dict[str, set[str]]) -> None:
    keys = list(table.keys())
    base = keys[0]
    for other in keys[1:]:
        if table[base] != table[other]:
            diff = sorted(table[base] ^ table[other])
            errors.append(f"{label}：{name} 的 {base}/{other} 键集不一致：{diff[:10]}")


def check_disjoint(
    errors: list[str],
    label: str,
    a: dict[str, set[str]],
    b: dict[str, set[str]],
    a_name: str,
    b_name: str,
) -> None:
    for lang in sorted(set(a) & set(b)):
        both = sorted(a[lang] & b[lang])
        if both:
            errors.append(f"{label}：{both[:10]} 同时在 {a_name} 与 {b_name}（{lang}）——一个 key 只许住一份")


def swift_sources(root: Path) -> str:
    return "\n".join(p.read_text(encoding="utf-8") for p in sorted((root / "apps/ios").rglob("*.swift")))


def check(root: Path) -> list[str]:
    errors: list[str] = []

    # 1. 跨端集合 vs 桌面前端字典 / 桌面原生字典
    shared = {l: set(load_json(root, f"assets/i18n/{l}.json")) for l in PROTOCOL_LANGS}
    desktop = {l: set(load_json(root, f"apps/desktop/src/i18n/{l}.json")) for l in DESKTOP_LANGS}
    native = {l: set(load_json(root, f"crates/diag/generated/desktop-native/{l}.json")) for l in DESKTOP_LANGS}

    check_parity(errors, "桌面/跨端字典", "assets/i18n", shared)
    check_parity(errors, "桌面/跨端字典", "apps/desktop/src/i18n", desktop)
    check_parity(errors, "桌面/跨端字典", "crates/diag/generated/desktop-native", native)
    check_disjoint(errors, "桌面/跨端字典", shared, desktop, "assets/i18n", "apps/desktop/src/i18n")
    check_disjoint(errors, "桌面/跨端字典", shared, native, "assets/i18n", "crates/diag/generated/desktop-native")

    # 2. Android 两份
    phone = {d: android_keys(root, d, "strings.xml") for d in RES_DIRS}
    only = {d: android_keys(root, d, "strings_android_only.xml") for d in RES_DIRS}
    check_parity(errors, "Android 文案", "strings.xml", phone)
    check_parity(errors, "Android 文案", "strings_android_only.xml", only)
    check_disjoint(errors, "Android 文案", phone, only, "strings.xml", "strings_android_only.xml")

    # 3. iOS 不许引用 Android 独有 key
    used = set(KEY_LIT.findall(swift_sources(root)))
    leaked = sorted(used & (only["values"] | only["values-zh"]))
    if leaked:
        errors.append(
            f"iOS 引用了只在 strings_android_only.xml 里的 key：{leaked[:10]}——"
            "两部手机都要说的句子应放在 i18n/mobile/，再跑 just i18n-gen"
        )

    # 4. 只加载 desktop-native 的 Rust 消费方
    native_dicts = {
        f"crates/diag/generated/desktop-native/{l}.json": load_json(root, f"crates/diag/generated/desktop-native/{l}.json")
        for l in DESKTOP_LANGS
    }
    diag = root / "crates/diag/src/lib.rs"
    if diag.exists():
        diag_text = diag.read_text(encoding="utf-8")
        for const, suffix in (("I18N_EN", "generated/desktop-native/en.json"), ("I18N_ZH", "generated/desktop-native/zh.json")):
            m = re.search(rf'pub const {const}: &str = include_str!\("([^"]+)"\)', diag_text)
            if not m or not m.group(1).endswith(suffix):
                errors.append(f"crates/diag 的 {const} 没指向 crates/diag/{suffix}——daemon ui_text 必须与 desktop-web 解耦")
    src_tauri = root / "apps/desktop/src-tauri/src/lib.rs"
    if src_tauri.exists():
        tauri_text = src_tauri.read_text(encoding="utf-8")
        for const, suffix in (("I18N_EN", "crates/diag/generated/desktop-native/en.json"), ("I18N_ZH", "crates/diag/generated/desktop-native/zh.json")):
            m = re.search(rf'const {const}: &str = include_str!\("([^"]+)"\)', tauri_text)
            if not m or not m.group(1).endswith(suffix):
                errors.append(f"apps/desktop/src-tauri/src/lib.rs 的 {const} 没指向 {suffix}——托盘必须与 desktop-web 解耦")

    for rel in ("apps/desktop/src-tauri/src/lib.rs", "crates/daemon/src/main.rs"):
        src = root / rel
        if not src.exists():
            continue
        text = src.read_text(encoding="utf-8")
        if "src-tauri" in rel:
            items = re.search(r"const TRAY_ITEMS[^=]*=\s*\[(.*?)\];", text, re.S)
            refs = set(UI_KEY_LIT.findall(items.group(1))) if items else set()
            refs |= set(re.findall(r'tray_text\([^,()]*,\s*"([^"]+)"', text))
            refs |= set(NATIVE_HINT_KEYS)
        else:
            refs = set(re.findall(r'ui_text\(\s*"([^"]+)"', text))
        for name, d in native_dicts.items():
            missing = sorted(refs - set(d))
            if missing:
                errors.append(f"{rel} 只加载 desktop-native，{name} 里却没有它引用的 {missing[:10]}——界面会静默显示 key 名")
    return errors


def self_test() -> int:
    """反证：每种放错都必须被抓到。"""
    cases = {
        "key 同时在跨端与桌面前端字典": lambda r: _json_add(r, "assets/i18n/en.json", "ui.paired_count", "x")
        or _json_add(r, "assets/i18n/zh.json", "ui.paired_count", "x")
        or _json_add(r, "assets/i18n/de.json", "ui.paired_count", "x")
        or _json_add(r, "assets/i18n/ja.json", "ui.paired_count", "x"),
        "跨端字典 de 与 en 键集不一致": lambda r: _json_add(r, "assets/i18n/de.json", "err.only_de", "x"),
        "桌面前端字典 en/zh 键集不一致": lambda r: _json_add(r, "apps/desktop/src/i18n/en.json", "ui.only_en", "x"),
        "iOS 引用的 key 挪进 strings_android_only.xml": lambda r: _move_android(r, "welcome_headline"),
        "托盘 key 只在跨端集合（托盘没 include 到）": lambda r: _json_move_native_to_shared(r, "ui.tray_quit"),
        "daemon 通知 key 只在跨端集合": lambda r: _json_move_native_to_shared(r, "ui.library_missing_notice_title"),
    }
    tmp = Path(tempfile.mkdtemp())
    fails = 0
    try:
        base = tmp / "base"
        for rel in (
            "assets/i18n",
            "apps/desktop/src/i18n",
            "crates/diag/generated/desktop-native",
            RES + "/values",
            RES + "/values-zh",
            "apps/ios",
            "apps/desktop/src-tauri/src",
            "crates/daemon/src",
            "crates/diag/src",
        ):
            src = REPO / rel
            if src.is_dir():
                shutil.copytree(src, base / rel, ignore=shutil.ignore_patterns("*.png", "*.xcassets", "build"))
        baseline = check(base)
        if baseline:
            print("self-test：基线本身就红，反证无从谈起：\n  " + "\n  ".join(baseline), file=sys.stderr)
            return 1
        for name, mutate in cases.items():
            root = tmp / f"case{len(name)}{abs(hash(name))}"
            shutil.copytree(base, root)
            mutate(root)
            if check(root):
                print(f"ok  反证「{name}」⇒ 红")
            else:
                print(f"✗   反证「{name}」⇒ 没红", file=sys.stderr)
                fails += 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 1 if fails else 0


def _json_add(root: Path, rel: str, key: str, val: str) -> None:
    p = root / rel
    d = json.loads(p.read_text(encoding="utf-8"))
    d[key] = val
    p.write_text(json.dumps(d, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def _json_move_native_to_shared(root: Path, key: str) -> None:
    for l in DESKTOP_LANGS:
        src = root / f"crates/diag/generated/desktop-native/{l}.json"
        d = json.loads(src.read_text(encoding="utf-8"))
        val = d.pop(key)
        src.write_text(json.dumps(d, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        _json_add(root, f"assets/i18n/{l}.json", key, val)
    for l in ("de", "ja"):
        _json_add(root, f"assets/i18n/{l}.json", key, "x")


def _move_android(root: Path, key: str) -> None:
    for d in RES_DIRS:
        phone, only = root / RES / d / "strings.xml", root / RES / d / "strings_android_only.xml"
        lines = phone.read_text(encoding="utf-8").split("\n")
        hit = [l for l in lines if f'name="{key}"' in l]
        phone.write_text("\n".join(l for l in lines if l not in hit), encoding="utf-8")
        only.write_text(only.read_text(encoding="utf-8").replace("</resources>", "\n".join(hit) + "\n</resources>"), encoding="utf-8")


def main() -> int:
    if "--self-test" in sys.argv[1:]:
        return self_test()
    errors = check(REPO)
    if errors:
        print("✗ 文案归属（#1302 / #2467）：\n  " + "\n  ".join(errors), file=sys.stderr)
        return 1
    print("ok: 文案按端归属——跨端四语/桌面前端与原生小表/Android 两份各自对齐、不重叠；iOS 没引用 Android 独有 key；托盘与 daemon 的 key 都在 desktop-native 小表里")
    return 0


if __name__ == "__main__":
    sys.exit(main())
