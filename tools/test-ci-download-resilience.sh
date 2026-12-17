#!/usr/bin/env bash
# #1595：CI 与发布链「外部下载不再被 GitHub 抖动卡住」的不变量（方案 docs/decisions/2026-11-10-ci-download-resilience.md）。
#
# 判据（读仓里的实际文件，不读思路）：
#   1. 跑 Gradle 的每条 workflow（含 gradle/actions/setup-gradle 的：ci-android / audit-deps / release / e2e）
#      都必须接 ./.github/actions/gradle-wrapper-cache，并且有一个 actions/cache/save 步骤同时满足
#      「if 带 success()」与「key 取 steps.gradle-dist.outputs.key」——否则每次都从 services.gradle.org
#      现拉发行版，GitHub 抖动时把 job / 发版卡住；没有 success() 又会把半截下载存进缓存。
#   2. tools/fetch-ffmpeg.sh 的每次 curl 调用都必须首参传 `-q`、带 `--globoff` 与 `--` URL 分隔；
#      官方 HTTPS 下载必须带 `curl -q -fL --globoff --proto '=https' --proto-redir '=https' --max-redirs 5 --retry 5 --retry-delay 2 --retry-all-errors`
#      且对 FFmpeg-Builds 校验 `%{url_effective}` 终跳域名；回环 HTTP 覆盖必须禁止 `-L` 重定向
#      （`curl -q -f --globoff --proto '=http' --retry 5 --retry-delay 2 --retry-all-errors`）。
#      verify_sha256 校验还在且 3 条下载路径（macOS Darwin / BtbN 主路径 / BtbN 回退路径）均有独立调用
#      （重试或新增回退不能换来「校验被绕开」），且 FFMPEG_BTBN_BRANCH="nX.Y" 的
#      版本号与 FFMPEG_WIN_ZIP / FFMPEG_LINUX_AMD64_TAR / FFMPEG_LINUX_ARM64_TAR 的 lgpl-X.Y 后缀、
#      FFMPEG_MAC_VER 主次版本（X.Y）一致（防升版漏改导致 404 或跨端版本漂移）。
#   3. 任何 workflow 都不许用 apt 装 just（#1683）：runner 解析 security.ubuntu.com 抖动时
#      `apt-get install just` 整步红，flow-tests 与汇总它的 gate 连坐假红。走 install-action
#      或带重试的二进制下载。
# 反证：把 workflows 与 fetch-ffmpeg.sh 复制到临时目录做变异（删缓存 action / 去掉 success() /
#       e2e 删缓存 action / 去掉 --retry-all-errors / --retry 5 改 0 / 去掉 curl -q /
#       去掉 --globoff / 去掉 --proto-redir '=https' / 给回环下载加回 -L / 去掉终跳域名校验 /
#       原地删掉校验函数体 / 原地删掉全部校验调用 / 分别单点删掉 macOS、BtbN 主路径、BtbN 回退路径的校验调用 /
#       lgpl-9.1 漂移成 lgpl-9.0 / FFMPEG_MAC_VER 主次版本漂移 /
#       ci-docs 装 just 改回 apt），每种都必须判红；原样必须判绿。
#
# 用法: tools/test-ci-download-resilience.sh
# 退出码: 0 全过 / 1 有失败
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

fail=0
ok() { echo "  ✅ $1"; }
ko() { echo "  ❌ $1"; fail=1; }

# check <仓库根>：有问题逐条打印到 stdout，退出码 1；全过退出 0、不打印。
check() {
  python3 -I - "$1" <<'PY'
import glob, os, re, sys

root = sys.argv[1]
bad = []

for path in sorted(glob.glob(os.path.join(root, ".github", "workflows", "*.yml"))):
    text = open(path, encoding="utf-8").read()
    if "gradle/actions/setup-gradle" not in text:
        continue
    name = os.path.basename(path)
    if "uses: ./.github/actions/gradle-wrapper-cache" not in text:
        bad.append(f"{name}: 跑 Gradle 却没接 ./.github/actions/gradle-wrapper-cache（发行版每次都现拉）")
    lines = text.splitlines()
    saved = False
    for i, line in enumerate(lines):
        if "actions/cache/save" in line:
            # if: 写在 uses: 前面，窗口往前多取几行才能把这一步的 if 一起看到。
            block = "\n".join(lines[max(0, i - 6):i + 9])
            if "steps.gradle-dist.outputs.key" in block and "success()" in block:
                saved = True
    if not saved:
        bad.append(
            f"{name}: 没有「只在 job 成功时保存」的发行版缓存步"
            "（actions/cache/save + if: success() + steps.gradle-dist.outputs.key）"
        )

# #1683：apt 装 just 会把整个 job 绑在 security.ubuntu.com 上。按命令行判（`\` 续行先并成一行），
# 只看 apt install 的参数里有没有 just——同一条命令装别的包或之后调用 just 都不算。
APT_INSTALL = re.compile(r"\bapt(?:-get)?\s+install\b")
for path in sorted(glob.glob(os.path.join(root, ".github", "workflows", "*.yml"))):
    name = os.path.basename(path)
    text = open(path, encoding="utf-8").read().replace("\\\n", " ")
    for line in text.splitlines():
        if not APT_INSTALL.search(line):
            continue
        args = line.split("install", 1)[1]
        pkgs = [t.strip("\"'") for t in args.split() if not t.startswith("-")]
        if "just" in pkgs:
            bad.append(
                f"{name}: 用 apt 装 just（runner 解析 security.ubuntu.com 抖动时整步红）"
                "——换 taiki-e/install-action 或带重试的二进制下载"
            )

fetch = os.path.join(root, "tools", "fetch-ffmpeg.sh")
text = open(fetch, encoding="utf-8").read()
fetch_fn_m = re.search(r"(?ms)^fetch\(\)\s*\{\n(.*?)\n\}", text)
https_curl = "curl -q -fL --globoff --proto '=https' --proto-redir '=https' --max-redirs 5 --retry 5 --retry-delay 2 --retry-all-errors"
loopback_curl = "curl -q -f --globoff --proto '=http' --retry 5 --retry-delay 2 --retry-all-errors"
if not fetch_fn_m:
    bad.append("tools/fetch-ffmpeg.sh: 缺少 fetch() 下载函数")
else:
    fetch_body = fetch_fn_m.group(1)
    if https_curl not in fetch_body:
        bad.append(f"tools/fetch-ffmpeg.sh: 官方 HTTPS 下载缺少 {https_curl}")
    if loopback_curl not in fetch_body:
        bad.append(f"tools/fetch-ffmpeg.sh: 回环下载缺少禁重定向命令 {loopback_curl}")
    if "%{url_effective}" not in fetch_body or "is_allowed_official_effective_url" not in fetch_body:
        bad.append("tools/fetch-ffmpeg.sh: fetch() 缺少终跳 url_effective 官方域名校验")

curl_lines = [
    (idx, line.strip())
    for idx, line in enumerate(text.splitlines(), 1)
    if not line.lstrip().startswith("#") and re.search(r"(?:^|\$\(|\s)curl\s+-", line)
]
if len(curl_lines) < 4:
    bad.append(f"tools/fetch-ffmpeg.sh: 期望至少 4 处收敛后的 curl 调用（实际 {len(curl_lines)}）")
for lineno, cline in curl_lines:
    if "curl -q " not in cline or "--globoff" not in cline or " -- " not in cline:
        bad.append(f"tools/fetch-ffmpeg.sh:{lineno}: curl 调用必须首参传 -q、带 --globoff 并用 -- 分隔 URL")
# 注释里也会出现 verify_sha256 字样，所以按结构判：函数要有定义，且全部三条下载路径
# （macOS Darwin / fetch_btbn 主路径 / fetch_btbn_fallback 回退路径）都以行首命令的形式调用它（#1632 / #2420）。
# 只留注释、删掉函数体或删掉任一条路径的调用都必须判红。
lines = text.splitlines()
defined = any(re.match(r"^verify_sha256\(\)\s*\{", line) for line in lines)
calls = sum(1 for line in lines if re.match(r"^\s*verify_sha256\s+\S", line))
if not defined:
    bad.append("tools/fetch-ffmpeg.sh: sha256 校验函数没有定义（重试不能换掉校验）")
else:
    if calls < 3:
        bad.append(f"tools/fetch-ffmpeg.sh: verify_sha256 的调用只有 {calls} 处（macOS / BtbN 主路径 / 回退路径共 3 条都必须校验）")
    darwin_m = re.search(r"(?ms)^[ \t]*Darwin\)\n(.*?)\n[ \t]*;;", text)
    if not darwin_m or not re.search(r"^\s*verify_sha256\s+.*FFMPEG_MAC_SHA256", darwin_m.group(1), re.M):
        bad.append("tools/fetch-ffmpeg.sh: macOS (Darwin) 下载路径缺少 verify_sha256 ... FFMPEG_MAC_SHA256 校验")
    btbn_m = re.search(r"(?ms)^fetch_btbn\(\)\s*\{\n(.*?)\n\}", text)
    if not btbn_m or not re.search(r"^\s*verify_sha256\s+\S", btbn_m.group(1), re.M):
        bad.append("tools/fetch-ffmpeg.sh: fetch_btbn 主路径缺少 verify_sha256 校验")
    fallback_m = re.search(r"(?ms)^fetch_btbn_fallback\(\)\s*\{\n(.*?)\n\}", text)
    if not fallback_m or not re.search(r"^\s*verify_sha256\s+\S", fallback_m.group(1), re.M):
        bad.append("tools/fetch-ffmpeg.sh: fetch_btbn_fallback 回退路径缺少 verify_sha256 校验")

branch_m = re.search(r'^FFMPEG_BTBN_BRANCH="n(\d+\.\d+)"\s*$', text, re.M)
if not branch_m:
    bad.append('tools/fetch-ffmpeg.sh: 缺少 FFMPEG_BTBN_BRANCH="nX.Y" 定义')
else:
    branch_ver = branch_m.group(1)
    for var in ("FFMPEG_WIN_ZIP", "FFMPEG_LINUX_AMD64_TAR", "FFMPEG_LINUX_ARM64_TAR"):
        vm = re.search(rf'^{var}="([^"]+)"\s*$', text, re.M)
        if not vm:
            bad.append(f"tools/fetch-ffmpeg.sh: 缺少 {var} 定义")
            continue
        val = vm.group(1)
        lgpl_m = re.search(r"lgpl-(\d+\.\d+)", val)
        if not lgpl_m:
            bad.append(f"tools/fetch-ffmpeg.sh: {var} 缺少 lgpl-X.Y 后缀（当前 {val!r}）")
        elif lgpl_m.group(1) != branch_ver:
            bad.append(
                f"tools/fetch-ffmpeg.sh: {var} 的 lgpl-{lgpl_m.group(1)} 与 FFMPEG_BTBN_BRANCH=n{branch_ver} 不一致"
            )
        if "${FFMPEG_BTBN_BRANCH}" not in val and f"n{branch_ver}" not in val:
            bad.append(
                f"tools/fetch-ffmpeg.sh: {var} 未对齐 FFMPEG_BTBN_BRANCH=n{branch_ver}（当前 {val!r}）"
            )
    mac_m = re.search(r'^FFMPEG_MAC_VER="(\d+\.\d+)(?:\.\d+)*"\s*$', text, re.M)
    if not mac_m:
        bad.append('tools/fetch-ffmpeg.sh: 缺少或格式非法的 FFMPEG_MAC_VER="X.Y[.Z]" 定义')
    elif mac_m.group(1) != branch_ver:
        bad.append(
            f"tools/fetch-ffmpeg.sh: FFMPEG_MAC_VER 主次版本 {mac_m.group(1)} 与 FFMPEG_BTBN_BRANCH=n{branch_ver} 不一致"
        )

for b in bad:
    print(b)
sys.exit(1 if bad else 0)
PY
}

echo "== 原样：Gradle 缓存接线、fetch-ffmpeg 重试、just 不走 apt 都成立 =="
if out="$(check "$ROOT")"; then
  ok "原样判绿"
else
  ko "原样判红："
  printf '%s\n' "$out" | sed 's/^/      /'
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# mutant <说明> <相对仓库根的文件> <sed 表达式>：复制一份 workflows 与 fetch-ffmpeg.sh，
# 对一个文件做 sed 变异，必须判红。
mutant() {
  local desc="$1" file="$2" expr="$3" dir
  dir="$TMP/m$RANDOM$RANDOM"
  mkdir -p "$dir/.github/workflows" "$dir/tools"
  cp "$ROOT"/.github/workflows/*.yml "$dir/.github/workflows/"
  cp "$ROOT/tools/fetch-ffmpeg.sh" "$dir/tools/"
  sed -E "$expr" "$dir/$file" >"$dir/$file.new" && mv "$dir/$file.new" "$dir/$file"
  if cmp -s "$dir/$file" "$ROOT/$file"; then
    ko "变异没生效（sed 没改到东西）：$desc"
    return
  fi
  if out="$(check "$dir")"; then
    ko "变异未判红：$desc"
  else
    ok "变异判红：$desc → $(printf '%s' "$out" | head -1)"
  fi
}

echo "== 反证：每种变异都必须判红 =="
mutant "release.yml 删掉缓存 action" .github/workflows/release.yml \
  "/gradle-wrapper-cache/d"
mutant "release.yml 的保存步去掉 success()" .github/workflows/release.yml \
  "s/if: success\\(\\) && steps\\.gradle-dist/if: always() \&\& steps.gradle-dist/"
mutant "e2e.yml 删掉缓存 action" .github/workflows/e2e.yml \
  "/gradle-wrapper-cache/d"
mutant "audit-deps.yml 删掉缓存 action" .github/workflows/audit-deps.yml \
  "/gradle-wrapper-cache/d"
mutant "fetch-ffmpeg.sh 去掉 --retry-all-errors" tools/fetch-ffmpeg.sh \
  "s/ --retry-all-errors//g"
mutant "fetch-ffmpeg.sh 把 --retry 5 改成 0" tools/fetch-ffmpeg.sh \
  "s/--retry 5/--retry 0/g"
mutant "fetch-ffmpeg.sh 去掉 curl -q（允许读取 ~/.curlrc）" tools/fetch-ffmpeg.sh \
  "s/curl -q /curl /g"
mutant "fetch-ffmpeg.sh 去掉 --globoff（允许 curl URL 展开）" tools/fetch-ffmpeg.sh \
  "s/ --globoff//g"
mutant "fetch-ffmpeg.sh 去掉 --proto-redir '=https'" tools/fetch-ffmpeg.sh \
  "s/ --proto-redir '=https'//"
mutant "fetch-ffmpeg.sh 给回环下载加回 -L 重定向" tools/fetch-ffmpeg.sh \
  "s/curl -q -f --globoff --proto '=http'/curl -q -fL --globoff --proto '=http'/"
mutant "fetch-ffmpeg.sh 去掉终跳 url_effective 域名校验" tools/fetch-ffmpeg.sh \
  "/is_allowed_official_effective_url/d"
mutant "fetch-ffmpeg.sh 原地删掉校验函数体（只留注释）" tools/fetch-ffmpeg.sh \
  "/^verify_sha256\(\) \{/,/^\}/d"
mutant "fetch-ffmpeg.sh 原地删掉全部校验调用（函数还在）" tools/fetch-ffmpeg.sh \
  "/^[[:space:]]*verify_sha256[[:space:]]+/d"
mutant "fetch-ffmpeg.sh 仅删掉 macOS (Darwin) 校验调用" tools/fetch-ffmpeg.sh \
  '/^[[:space:]]*Darwin\)/,/^[[:space:]]*;;/ { /^[[:space:]]*verify_sha256[[:space:]]+/d; }'
mutant "fetch-ffmpeg.sh 仅删掉 fetch_btbn 主路径校验调用" tools/fetch-ffmpeg.sh \
  '/^fetch_btbn\(\) \{/,/^\}/ { /^[[:space:]]*verify_sha256[[:space:]]+/d; }'
mutant "fetch-ffmpeg.sh 仅删掉 fetch_btbn_fallback 回退校验调用" tools/fetch-ffmpeg.sh \
  '/^fetch_btbn_fallback\(\) \{/,/^\}/ { /^[[:space:]]*verify_sha256[[:space:]]+/d; }'
mutant "fetch-ffmpeg.sh 的 FFMPEG_WIN_ZIP 后缀 lgpl-9.1 漂移成 lgpl-9.0" tools/fetch-ffmpeg.sh \
  's/(FFMPEG_WIN_ZIP=.*)lgpl-9\.1/\1lgpl-9.0/'
mutant "fetch-ffmpeg.sh 的 FFMPEG_MAC_VER 主次版本与 BtbN 分支漂移" tools/fetch-ffmpeg.sh \
  's/^FFMPEG_MAC_VER="9\.1"/FFMPEG_MAC_VER="9.0.2"/'
mutant "ci-docs.yml 装 just 改回 apt" .github/workflows/ci-docs.yml \
  "s|uses: taiki-e/install-action@[0-9a-f]+.*|run: sudo apt-get install -y -qq just|"

if [ "$fail" -eq 0 ]; then
  echo "== ci-download-resilience: green ✅ =="
else
  echo "== ci-download-resilience: RED ❌ =="
fi
exit "$fail"
