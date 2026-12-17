#!/usr/bin/env bash
# Fetch a static ffmpeg binary into tools/ffmpeg/ for machines without one.
# media-codec discovery order: PPF_FFMPEG env → <exe_dir>/tools/ffmpeg →
# PATH. This script serves dev machines and the Windows CI lane
# (ci-rust.yml `test (windows)`; the Linux lane uses apt instead).
#
# Usage: tools/fetch-ffmpeg.sh [dest_dir]   (default: tools/ffmpeg)
#   PPF_FFMPEG_FORCE_FETCH=1  ignore any ffmpeg already on PATH and fetch the
#                             verified build anyway (CI uses this — see below).
#
# ── 供应链口径 ──────────────────────────────────────────────────────────
# SEC-06 (#252) 之前三条分支都是**无版本、无校验**的滚动地址（gyan.dev /
# evermeet getrelease / johnvansickle release-*-static），每次拉一个「当时
# 最新」的可执行文件下来就执行。SEC-06 / SEC-08 (#363) 把三条都改成「钉死
# 不可变 tag + 本仓写死的 SHA256」。
#
# #700 起 Windows / Linux 改了口径，macOS 不变：
#   Windows / Linux → BtbN 的**固定地址** `releases/download/latest/
#                     ffmpeg-n9.1-latest-*-lgpl-9.1.*`：锁死 9.1 这条
#                     release 分支（只进 bug 修复，不跳大版本），校验用
#                     **同一个 release 里官方的 checksums.sha256**。
#   macOS           → evermeet.cx 带版本号的固定地址 + 本仓写死的 SHA256
#                     （BtbN 不出 macOS 构建；evermeet 的版本地址不会过期）。
#
# 为什么 Windows / Linux 不再钉 autobuild tag（#700）：BtbN 的 autobuild
# tag 只保留约 14 天，旧 tag 会被**删除**。钉死 tag 等于给 CI 埋一个两周
# 一次的定时炸弹——2026-09-20 那个 tag 在 10-05 被删，`test (windows)`
# 当场每次都红在 404 上；换上去的 10-05 tag 预计 10-19 前后同样消失。
#
# 这个口径**放松了什么、没放松什么**（验收人 2026-10-10 拍板接受）：
#   - 仍然 fail-closed：拿不到官方校验和、或文件与之不符，一律删文件 +
#     非零退出，绝不「校验不了就先用着」。能挡住传输损坏、截断、CDN 投毒。
#   - 放松的是「冻结点」：校验和来自发布方而不是本仓，所以挡不住 BtbN 本身
#     被攻破后连同 checksums 一起换包；内容也会随 9.1 分支的修复版更新。
#     这里只在 CI 上把 ffmpeg 当外部工具跑缩略图测试，产品从不捆绑它，
#     接受这个取舍。
#
# 👉 升级大版本时：改 FFMPEG_BTBN_BRANCH（n9.1 → nX.Y）和文件名里的
#    lgpl-X.Y；macOS 那条 evermeet 版本与之保持同一大版本。改完把官方
#    checksum 那一行改错一位跑一次反证 → 本脚本必须非零退出。
set -euo pipefail

# 尽早从导出环境中摘除 GitHub 凭据，仅保留非导出变量供回退元数据 API 使用；
# 资产下载、解压（unzip/tar/powershell）与外部 ffmpeg 二进制探针一律不再继承令牌。
_FFMPEG_API_TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
export -n _FFMPEG_API_TOKEN 2>/dev/null || true
unset GITHUB_TOKEN GH_TOKEN

# ── Windows + Linux：FFmpeg-Builds/FFmpeg-Builds ────────────────────────
# 2026-12 起上游已由 BtbN/FFmpeg-Builds 迁至 FFmpeg-Builds/FFmpeg-Builds。
# `latest` 这个 release 每天重建，通常 `ffmpeg-<分支>-latest-*` 的文件名直接存在，
# 但每日重建窗口内浮动标签 `releases/tags/latest` 会短暂下线返 404（#2420）。
# 正常路径直走 `latest`（0 次 GitHub API 调用）；仅当 `latest` 下载失败时，再回退查询
# 最近非草稿的 `autobuild-*` release（同 release 含 `checksums.sha256` 与严格匹配的
# `n9.1` 非 shared lgpl 资产），仍严格 fail-closed 校验 SHA256。
#
# asset 由 GitHub Releases 托管，对 CI runner 出口 IP 不限流 —— gyan.dev
# 当初正是对 runner 返 503 才暴露出这条 lane 的脆弱（#252）。
# 选 `lgpl` 而非 `gpl`：该构建 `--disable-libx264 --disable-libx265
# --disable-libxvid`，不含 GPL 组件，与 BUILD-08 给 libheif 选 `[core]`
# 摘掉 x265 是同一个取舍。
FFMPEG_BTBN_BASE="${PPF_FFMPEG_BTBN_BASE:-https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/latest}"
FFMPEG_BTBN_BASE="${FFMPEG_BTBN_BASE%/}"
FFMPEG_BTBN_API_URL="${PPF_FFMPEG_BTBN_API_URL:-https://api.github.com/repos/FFmpeg-Builds/FFmpeg-Builds/releases?per_page=10}"
FFMPEG_BTBN_BRANCH="n9.1"

FFMPEG_WIN_ZIP="ffmpeg-${FFMPEG_BTBN_BRANCH}-latest-win64-lgpl-9.1.zip"
FFMPEG_LINUX_AMD64_TAR="ffmpeg-${FFMPEG_BTBN_BRANCH}-latest-linux64-lgpl-9.1.tar.xz"
FFMPEG_LINUX_ARM64_TAR="ffmpeg-${FFMPEG_BTBN_BRANCH}-latest-linuxarm64-lgpl-9.1.tar.xz"

# ── macOS：evermeet.cx ────────────────────────────────────────────────
# BtbN **不出 macOS 构建**（该 release 只有 win64/winarm64/linux64/
# linuxarm64），所以 macOS 只能另找来源。
# evermeet 的 `getrelease/zip` 是滚动地址，**但它同时提供带版本号的固定
# 地址** `https://evermeet.cx/ffmpeg/ffmpeg-<ver>.zip`（由
# `https://evermeet.cx/ffmpeg/info/ffmpeg/release` 这个 JSON 接口给出），
# 钉的就是后者。大版本 9.1 与上面 BtbN 的 n9.1 分支对齐，是刻意选的。
#
# ⚠️ **许可不对称，必须知情**：evermeet 的构建是 **GPL** 的
# （二进制里实测含 `--enable-gpl --enable-libx264 --enable-libx265`），
# 而 Windows/Linux 用的 BtbN 是 LGPL。这里接受这个不对称，理由：
#   - 本仓只把 ffmpeg 当**外部命令执行**（`Command::new(ffmpeg)`），不链接
#     它、不分发它；GPL 的义务附着在分发与链接上，不附着在「运行一个工具」。
#   - **产品从不捆绑 ffmpeg** —— release.yml 与各打包脚本对 ffmpeg 零引用，
#     用户机器上没有 ffmpeg 时由 media-codec::ql_fallback 的
#     video_thumbs_survive_a_machine_without_ffmpeg 守着降级路径。
# 🔴 **重估触发条件**：哪天真要把 ffmpeg 捆进 macOS 安装包（MOB-74 菜单里
#    的方案 A），这个 GPL 选择**必须在发版之前重新评估**，否则就是带着
#    GPL 组件分发。那一刻请回到本注释。
FFMPEG_MAC_VER="9.1"
FFMPEG_MAC_SHA256="9962f7b3c01af9ac89673c91df9ef998343a280ac0857c295e2d2a301820598a"

DEST="${1:-$(dirname "$0")/ffmpeg}"
mkdir -p "$DEST"

_PPASS_TMP_RELEASES=""
_PPASS_TMP_SUMS=""
# shellcheck disable=SC2329
cleanup_tmp_files() {
  [ -n "${_PPASS_TMP_RELEASES:-}" ] && rm -f "$_PPASS_TMP_RELEASES"
  [ -n "${_PPASS_TMP_SUMS:-}" ] && rm -f "$_PPASS_TMP_SUMS"
  return 0
}
trap cleanup_tmp_files EXIT

# 校验和比对。**fail-closed**：算不出、对不上，一律删文件 + 非零退出，
# 绝不「校验不了就先用着」。
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

verify_sha256() {
  local file="$1" expected="$2" actual=""
  actual="$(sha256_of "$file")"
  if [ -z "$actual" ]; then
    echo "no sha256 tool (sha256sum/shasum) available —— 拒绝使用未校验的下载" >&2
    rm -f "$file"
    exit 1
  fi
  if [ "$actual" != "$expected" ]; then
    echo "SHA256 MISMATCH —— 下载物与期望的校验和不符，已删除并中止：" >&2
    echo "  file:     $file" >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $actual" >&2
    rm -f "$file"
    exit 1
  fi
  echo "sha256 verified: $actual"
}

is_valid_sha256() {
  local val="$1"
  [ "${#val}" -eq 64 ] || return 1
  case "$val" in
    *[!0-9a-f]*) return 1 ;;
  esac
  return 0
}

lookup_checksum() {
  local sums_file="$1" target="$2"
  awk -v f="$target" '{ sub(/\r$/, ""); if (NF == 2 && $2 == f) print tolower($1) }' "$sums_file"
}

url_has_unsafe_path() {
  local url="$1" rest="" authority="" tail="" path=""
  local dot_re='(^|/)\.\.?(/|$)'
  local pct_re='%2[eEfF]|%5[cC]'
  if [[ "$url" != *://* ]]; then
    return 0
  fi
  case "$url" in
    *\\*) return 0 ;;
  esac
  rest="${url#*://}"
  authority="${rest%%[/?#]*}"
  tail="${rest#"$authority"}"
  if [ -z "$tail" ]; then
    return 1
  fi
  # 路径与查询串禁止 curl glob 字符（{ } [ ]；IPv6 的 [::1] 仅允许出现在 authority）
  case "$tail" in
    *'{'*|*'}'*|*'['*|*']'*) return 0 ;;
  esac
  # 路径与查询串禁止百分号编码的点/斜杠/反斜杠（%2e/%2f/%5c，不区分大小写）
  if [[ "$tail" =~ $pct_re ]]; then
    return 0
  fi
  path="${tail%%[?#]*}"
  if [ -n "$path" ] && [[ "$path" =~ $dot_re ]]; then
    return 0
  fi
  return 1
}

extract_loopback_origin() {
  local url="$1"
  local re='^http://(127\.0\.0\.1|\[::1\]):([1-9][0-9]{0,4})(/|$)'
  case "$url" in
    *[[:cntrl:][:space:]]*|*#*) return 1 ;;
  esac
  if url_has_unsafe_path "$url"; then
    return 1
  fi
  if [[ "$url" =~ $re ]] && [ "${BASH_REMATCH[2]}" -le 65535 ]; then
    printf 'http://%s:%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    return 0
  fi
  return 1
}

is_official_github_api_url() {
  local url="$1"
  local re='^https://api\.github\.com/repos/FFmpeg-Builds/FFmpeg-Builds/releases(\?[^#[:cntrl:][:space:]]*)?$'
  case "$url" in
    *[[:cntrl:][:space:]]*|*#*) return 1 ;;
  esac
  if url_has_unsafe_path "$url"; then
    return 1
  fi
  [[ "$url" =~ $re ]]
}

is_official_download_base_url() {
  local url="$1"
  local re='^https://github\.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/[^/@?#]+$'
  case "$url" in
    *[[:cntrl:][:space:]]*|*#*) return 1 ;;
  esac
  if url_has_unsafe_path "$url"; then
    return 1
  fi
  [[ "$url" =~ $re ]]
}

is_official_download_asset_url() {
  local url="$1"
  local re='^https://github\.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/[^/@?#]+/[^/@?#]+$'
  case "$url" in
    *[[:cntrl:][:space:]]*|*#*) return 1 ;;
  esac
  if url_has_unsafe_path "$url"; then
    return 1
  fi
  [[ "$url" =~ $re ]]
}

is_allowed_download_asset_url() {
  local url="$1" loopback_origin="$2"
  case "$url" in
    *[[:cntrl:][:space:]]*|*#*) return 1 ;;
  esac
  if url_has_unsafe_path "$url"; then
    return 1
  fi
  if is_official_download_asset_url "$url"; then
    return 0
  fi
  if [ -n "$loopback_origin" ] && [[ "$url" == "${loopback_origin}/"* ]]; then
    return 0
  fi
  return 1
}

is_allowed_official_effective_url() {
  local url="$1"
  local re='^https://(github\.com|release-assets\.githubusercontent\.com|objects\.githubusercontent\.com|github-releases\.githubusercontent\.com)(:443)?(/|$)'
  case "$url" in
    *[[:cntrl:][:space:]]*) return 1 ;;
  esac
  [[ "$url" =~ $re ]]
}

# --retry 只兜网络抖动；它兜不住校验和不符（那是 verify_sha256 的事，且不重试）。
# 所有 curl 首参传 -q（忽略 ~/.curlrc）、加 --globoff（禁用 URL 展开）、用 -- 分隔 URL：
#   - 回环 HTTP 覆盖：禁止一切重定向（不传 -L，限定 --proto '=http'），非 200（含 301/302）立即 fail-closed 退出；
#   - 官方 HTTPS：限定 --proto '=https' --proto-redir '=https' --max-redirs 5；
#     FFmpeg-Builds 终跳 host 必须落在 GitHub 官方发布域名白名单内，否则删文件并 fail-closed 退出。
fetch() {
  local url="$1" out="$2"
  local http_code="" meta="" effective_url="" curl_rc=0
  if extract_loopback_origin "$url" >/dev/null; then
    http_code="$(curl -q -f --globoff --proto '=http' --retry 5 --retry-delay 2 --retry-all-errors -w '%{http_code}' -o "$out" -- "$url")" || curl_rc=$?
    if [ "$curl_rc" -ne 0 ]; then
      rm -f "$out"
      return "$curl_rc"
    fi
    http_code="${http_code%$'\r'}"
    if [ "$http_code" != "200" ]; then
      rm -f "$out"
      echo "refusing non-200 HTTP status ${http_code} (redirects disabled) for loopback URL: ${url}" >&2
      exit 1
    fi
    return 0
  fi

  if [[ "$url" != https://* ]]; then
    rm -f "$out"
    echo "refusing non-HTTPS download URL: ${url}" >&2
    exit 1
  fi
  if url_has_unsafe_path "$url"; then
    rm -f "$out"
    echo "refusing unsafe download URL: ${url}" >&2
    exit 1
  fi

  meta="$(curl -q -fL --globoff --proto '=https' --proto-redir '=https' --max-redirs 5 --retry 5 --retry-delay 2 --retry-all-errors -w '%{http_code} %{url_effective}' -o "$out" -- "$url")" || curl_rc=$?
  if [ "$curl_rc" -ne 0 ]; then
    rm -f "$out"
    return "$curl_rc"
  fi
  meta="${meta%$'\r'}"
  http_code="${meta%% *}"
  effective_url="${meta#* }"
  if [ "$http_code" != "200" ] || [ "$effective_url" = "$meta" ]; then
    rm -f "$out"
    echo "refusing unexpected HTTP status ${http_code} for download URL: ${url}" >&2
    exit 1
  fi
  if [[ "$url" == https://github.com/FFmpeg-Builds/* ]] && ! is_allowed_official_effective_url "$effective_url"; then
    rm -f "$out"
    echo "refusing untrusted redirect target for FFmpeg-Builds download: ${effective_url}" >&2
    exit 1
  fi
}

# 仅在查询官方 api.github.com 元数据时经 stdin (`curl --config -`) 附带 Bearer 令牌（绝不进进程 argv），
# 首参传 `-q` 忽略 ~/.curlrc 且禁用 `-L` 自动重定向，绝不向回环测试覆盖或资产/CDN 下载传递令牌。
fetch_github_api() {
  local url="$1" out="$2" token="${_FFMPEG_API_TOKEN:-}"
  local is_official="0" proto="=http" http_code="" curl_rc=0
  if is_official_github_api_url "$url"; then
    is_official="1"
    proto="=https"
  elif ! extract_loopback_origin "$url" >/dev/null; then
    echo "refusing unsafe GitHub API URL: $url" >&2
    return 1
  fi
  local -a headers=(
    -H "Accept: application/vnd.github+json"
    -H "X-GitHub-Api-Version: 2022-11-28"
    -H "User-Agent: P-Pass-fetch-ffmpeg"
  )
  if [ "$is_official" = "1" ] && [ -n "$token" ]; then
    case "$token" in
      *[[:cntrl:][:space:]]*|*\"*|*\\*)
        echo "refusing malformed GitHub token" >&2
        return 1
        ;;
    esac
    http_code="$(
      printf 'header = "Authorization: Bearer %s"\n' "$token" | \
        curl -q -fsS --globoff --proto "$proto" --retry 3 --retry-delay 2 "${headers[@]}" --config - -w '%{http_code}' -o "$out" -- "$url"
    )" || curl_rc=$?
  else
    http_code="$(
      curl -q -fsS --globoff --proto "$proto" --retry 3 --retry-delay 2 "${headers[@]}" -w '%{http_code}' -o "$out" -- "$url"
    )" || curl_rc=$?
  fi
  if [ "$curl_rc" -ne 0 ]; then
    rm -f "$out"
    return "$curl_rc"
  fi
  http_code="${http_code%$'\r'}"
  if [ "$http_code" != "200" ]; then
    rm -f "$out"
    echo "refusing unexpected HTTP status ${http_code} from GitHub API: ${url}" >&2
    return 1
  fi
}

# 从 releases JSON 挑选最新一个同时满足下列条件的非草稿/非预发布 autobuild-* release：
#   1. 含恰好 1 条 checksums.sha256 资产（合法官方下载 URL 或同源回环测试 URL）；
#   2. 含恰好 1 条匹配 $asset_re 的资产（合法官方下载 URL 或同源回环测试 URL），绝不误选 -shared/-gpl/其他分支。
# 跨 macOS / Linux / Windows Git Bash 兼容（支持 jq 与 python3/python/py；均不可用时 fail-closed）。
select_btbn_fallback_asset() {
  local releases_json="$1" asset_re="$2" loopback_origin="$3"
  if command -v jq >/dev/null 2>&1 && jq --version >/dev/null 2>&1; then
    jq -r --arg re "$asset_re" --arg loopback_origin "$loopback_origin" '
      def valid_url:
        (type == "string")
        and (test("[[:cntrl:][:space:]#\\\\]") | not)
        and (
          sub("^[^:]+://[^/?#]+"; "")
          | (test("[{}\\[\\]]") | not)
            and (test("%2[eEfF]|%5[cC]") | not)
            and (split("?")[0] | test("(^|/)\\.\\.?(/|$)") | not)
        )
        and (
          test("^https://github\\.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/[^/@?#]+/[^/@?#]+$")
          or ($loopback_origin != "" and startswith($loopback_origin + "/"))
        );
      if type == "array" then
        [
          .[]
          | select(type == "object")
          | select(.draft == false and .prerelease == false)
          | select((.tag_name | type) == "string" and (.tag_name | startswith("autobuild-")) and ((.tag_name | test("[[:cntrl:][:space:]]")) | not))
          | select((.assets | type) == "array")
          | . as $rel
          | ($rel.assets | map(select(type == "object" and .name == "checksums.sha256" and (.browser_download_url | valid_url)))) as $sums
          | ($rel.assets | map(select(type == "object" and ((.name | type) == "string") and (.name | test($re)) and ((.name | test("[[:cntrl:][:space:]]")) | not) and (.browser_download_url | valid_url)))) as $bins
          | select(($sums | length) == 1 and ($bins | length) == 1)
          | "\($rel.tag_name)\t\($bins[0].name)\t\($bins[0].browser_download_url)\t\($sums[0].browser_download_url)"
        ] | .[0] // empty
      else
        empty
      end
    ' < "$releases_json"
    return
  fi

  local py
  for py in python3 python py; do
    if command -v "$py" >/dev/null 2>&1 && "$py" -c 'import json, re, sys; sys.exit(0 if sys.version_info[0] == 3 else 1)' >/dev/null 2>&1; then
      PPF_ASSET_RE="$asset_re" PPF_LOOPBACK_ORIGIN="$loopback_origin" "$py" -c '
import json, os, re, sys

asset_re = re.compile(os.environ["PPF_ASSET_RE"])
loopback_origin = os.environ.get("PPF_LOOPBACK_ORIGIN", "")
official_dl_re = re.compile(
    r"^https://github\.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/[^/@?#]+/[^/@?#]+$"
)
unsafe_tail_re = re.compile(r"[{}\[\]\\]|%2[eEfF]|%5[cC]")
dot_seg_re = re.compile(r"(^|/)\.\.?(/|$)")

def no_ctrl_or_ws(s):
    return isinstance(s, str) and not any(ch.isspace() or ord(ch) < 32 or ord(ch) == 127 for ch in s)

def valid_url(u):
    if not no_ctrl_or_ws(u) or "#" in u or "\\" in u or "://" not in u:
        return False
    rest = u.split("://", 1)[1]
    tail = re.sub(r"^[^/?#]+", "", rest)
    if unsafe_tail_re.search(tail):
        return False
    path = tail.split("?", 1)[0]
    if dot_seg_re.search(path):
        return False
    if official_dl_re.match(u):
        return True
    return bool(loopback_origin) and u.startswith(loopback_origin + "/")

try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)

if not isinstance(data, list):
    sys.exit(0)

for rel in data:
    if not isinstance(rel, dict):
        continue
    if rel.get("draft") is not False or rel.get("prerelease") is not False:
        continue
    tag = rel.get("tag_name")
    if not no_ctrl_or_ws(tag) or not tag.startswith("autobuild-"):
        continue
    assets = rel.get("assets")
    if not isinstance(assets, list):
        continue
    sums = [
        a for a in assets
        if isinstance(a, dict)
        and a.get("name") == "checksums.sha256"
        and valid_url(a.get("browser_download_url"))
    ]
    bins = [
        a for a in assets
        if isinstance(a, dict)
        and no_ctrl_or_ws(a.get("name"))
        and asset_re.search(a["name"])
        and valid_url(a.get("browser_download_url"))
    ]
    if len(sums) == 1 and len(bins) == 1:
        b = bins[0]
        s = sums[0]
        print("\t".join((tag, b["name"], b["browser_download_url"], s["browser_download_url"])))
        break
' < "$releases_json"
      return
    fi
  done

  echo "no JSON parser (jq or python3/python/py) available for FFmpeg-Builds fallback — refusing unverified download" >&2
  return 1
}

fetch_btbn_fallback() {
  local asset="$1" out="$2"
  local prefix="ffmpeg-${FFMPEG_BTBN_BRANCH}-latest-"
  if [[ "$asset" != "${prefix}"* ]]; then
    echo "无法从资产名 ${asset} 推导回退匹配模式" >&2
    exit 1
  fi
  local suffix="${asset#"$prefix"}"
  if [ -z "$suffix" ]; then
    echo "资产名 ${asset} 缺少目标后缀" >&2
    exit 1
  fi
  case "$FFMPEG_BTBN_BRANCH" in
    *[!A-Za-z0-9._-]*) echo "非法分支名：${FFMPEG_BTBN_BRANCH}" >&2; exit 1 ;;
  esac
  case "$suffix" in
    *[!A-Za-z0-9._-]*) echo "非法资产后缀：${suffix}" >&2; exit 1 ;;
  esac

  local branch_esc suffix_esc asset_re loopback_origin=""
  branch_esc="$(printf '%s' "$FFMPEG_BTBN_BRANCH" | sed 's/\./\\./g')"
  suffix_esc="$(printf '%s' "$suffix" | sed 's/\./\\./g')"
  asset_re="^ffmpeg-${branch_esc}(\\.[0-9]+)?(-[0-9]+-g[0-9a-f]+)?-${suffix_esc}\$"

  if is_official_github_api_url "$FFMPEG_BTBN_API_URL"; then
    loopback_origin=""
  elif loopback_origin="$(extract_loopback_origin "$FFMPEG_BTBN_API_URL")"; then
    local base_origin=""
    if base_origin="$(extract_loopback_origin "$FFMPEG_BTBN_BASE")"; then
      if [ "$base_origin" != "$loopback_origin" ]; then
        echo "refusing cross-origin loopback override (base=${base_origin}, api=${loopback_origin})" >&2
        exit 1
      fi
    fi
  else
    echo "refusing untrusted FFMPEG_BTBN_API_URL: $FFMPEG_BTBN_API_URL" >&2
    exit 1
  fi

  local releases_json="" sums=""
  releases_json="$(mktemp "$DEST/.ppass-ffmpeg-releases.XXXXXX")"
  _PPASS_TMP_RELEASES="$releases_json"
  sums="$(mktemp "$DEST/.ppass-ffmpeg-checksums.XXXXXX")"
  _PPASS_TMP_SUMS="$sums"
  local api_rc=0
  fetch_github_api "$FFMPEG_BTBN_API_URL" "$releases_json" || api_rc=$?
  _FFMPEG_API_TOKEN=""
  if [ "$api_rc" -ne 0 ]; then
    rm -f "$releases_json" "$sums"
    _PPASS_TMP_RELEASES=""
    _PPASS_TMP_SUMS=""
    echo "拉取 FFmpeg-Builds releases 列表失败（无法回退）" >&2
    exit 1
  fi

  local selected=""
  if ! selected="$(select_btbn_fallback_asset "$releases_json" "$asset_re" "$loopback_origin" | tr -d '\r')"; then
    rm -f "$releases_json" "$sums"
    _PPASS_TMP_RELEASES=""
    _PPASS_TMP_SUMS=""
    exit 1
  fi
  rm -f "$releases_json"
  _PPASS_TMP_RELEASES=""

  if [ -z "$selected" ]; then
    rm -f "$sums"
    _PPASS_TMP_SUMS=""
    echo "未在近期非草稿 autobuild-* release 中找到同时包含 checksums.sha256 与 ${asset_re} 的发布" >&2
    exit 1
  fi

  local tag="" resolved_name="" bin_url="" sums_url="" extra=""
  IFS=$'\t' read -r tag resolved_name bin_url sums_url extra <<< "$selected"
  if [ -z "$tag" ] || [ -z "$resolved_name" ] || [ -z "$bin_url" ] || [ -z "$sums_url" ] || [ -n "$extra" ]; then
    rm -f "$sums"
    _PPASS_TMP_SUMS=""
    echo "回退 release 元数据格式异常，拒绝继续" >&2
    exit 1
  fi
  if ! is_allowed_download_asset_url "$bin_url" "$loopback_origin" || ! is_allowed_download_asset_url "$sums_url" "$loopback_origin"; then
    rm -f "$sums"
    _PPASS_TMP_SUMS=""
    echo "回退 release 下载地址未通过白名单校验，拒绝继续" >&2
    exit 1
  fi

  echo "fallback release: $tag ($resolved_name)" >&2
  if ! fetch "$bin_url" "$out" || ! fetch "$sums_url" "$sums"; then
    rm -f "$out" "$sums"
    _PPASS_TMP_SUMS=""
    echo "下载回退 release ${tag} 的产物或 checksums.sha256 失败" >&2
    exit 1
  fi

  local expected=""
  expected="$(lookup_checksum "$sums" "$resolved_name")"
  rm -f "$sums"
  _PPASS_TMP_SUMS=""
  if ! is_valid_sha256 "$expected"; then
    echo "回退 release ${tag} 的 checksums.sha256 里没有合法的 ${resolved_name} 校验条目 —— 拒绝使用未校验的下载" >&2
    rm -f "$out"
    exit 1
  fi

  verify_sha256 "$out" "$expected"
}

# FFmpeg-Builds：正常直取 latest 的 asset + 同 release 官方 checksums.sha256（0 次 API 调用）。
# `latest` 每日重建一次：
#   - 重建窗口拿到「新文件 + 旧 checksums」时整组重取一次；第二次仍不符则 fail-closed 失败；
#   - 若 `latest` 浮动标签短暂下线（404 / 下载失败），才触发 fetch_btbn_fallback 从近期
#     autobuild-* release 拉取对应分支产物与同 release checksums.sha256 并严格校验。
fetch_btbn() {
  local asset="$1" out="$2" sums="" expected="" attempt
  case "$FFMPEG_BTBN_BASE" in
    *[[:cntrl:][:space:]]*|*\?*|*#*)
      echo "refusing unsafe FFMPEG_BTBN_BASE: $FFMPEG_BTBN_BASE" >&2
      exit 1
      ;;
  esac
  if url_has_unsafe_path "$FFMPEG_BTBN_BASE" || { ! is_official_download_base_url "$FFMPEG_BTBN_BASE" && ! extract_loopback_origin "$FFMPEG_BTBN_BASE" >/dev/null; }; then
    echo "refusing untrusted FFMPEG_BTBN_BASE: $FFMPEG_BTBN_BASE" >&2
    exit 1
  fi
  for attempt in 1 2; do
    sums="$(mktemp "$DEST/.ppass-ffmpeg-checksums.XXXXXX")"
    _PPASS_TMP_SUMS="$sums"
    if ! fetch "$FFMPEG_BTBN_BASE/$asset" "$out" || ! fetch "$FFMPEG_BTBN_BASE/checksums.sha256" "$sums"; then
      rm -f "$out" "$sums"
      _PPASS_TMP_SUMS=""
      echo "FFmpeg-Builds latest 下载失败（可能撞上每日重建 404 窗口），尝试回退到最近一个完整 autobuild-* release" >&2
      fetch_btbn_fallback "$asset" "$out"
      return
    fi
    expected="$(lookup_checksum "$sums" "$asset")"
    rm -f "$sums"
    _PPASS_TMP_SUMS=""
    if ! is_valid_sha256 "$expected"; then
      echo "官方 checksums.sha256 里没有合法的 $asset 校验条目 —— 拒绝使用未校验的下载" >&2
      rm -f "$out"
      exit 1
    fi
    if [ "$attempt" = 1 ] && [ "$(sha256_of "$out")" != "$expected" ]; then
      echo "sha256 与官方 checksums 不符，可能撞上 latest 重建窗口，整组重取一次" >&2
      continue
    fi
    break
  done
  verify_sha256 "$out" "$expected"
}

# PATH 上已有 ffmpeg 就不折腾 —— 但 CI 必须绕开这条。
# 理由：这条早退意味着「runner 镜像哪天自带了 ffmpeg，CI 就会静默改用那个
# 未经本仓校验的二进制」，钉版本+校验和的努力当场归零（而且没人会发现）。
# 所以 ci-rust.yml 里设 PPF_FFMPEG_FORCE_FETCH=1，CI 永远用本脚本校验过的那一个。
if [ -z "${PPF_FFMPEG_FORCE_FETCH:-}" ] && command -v ffmpeg >/dev/null 2>&1; then
  echo "ffmpeg already on PATH ($(command -v ffmpeg)) — nothing to do."
  echo "Set PPF_FFMPEG_FORCE_FETCH=1 to fetch the verified build anyway."
  exit 0
fi

# Windows 解压兜底：优先使用 unzip；若 runner 镜像移除 unzip（如 windows-2025-vs2026），
# 回退到 PowerShell System.IO.Compression.ZipFile，并严格 fail-closed：
# 仅接受恰好 1 条 */bin/ffmpeg.exe 条目且固定写往 $dest_dir/ffmpeg.exe。
extract_win_ffmpeg() {
  local zip_path="$1" dest_dir="$2"
  if command -v unzip >/dev/null 2>&1; then
    unzip -jo "$zip_path" '*/bin/ffmpeg.exe' -d "$dest_dir"
    return
  fi

  local ps=""
  if command -v powershell.exe >/dev/null 2>&1; then
    ps="powershell.exe"
  elif command -v pwsh >/dev/null 2>&1; then
    ps="pwsh"
  else
    echo "no unzip or PowerShell (powershell.exe/pwsh) available to extract $zip_path" >&2
    return 1
  fi

  local win_zip="$zip_path" win_dest_exe="$dest_dir/ffmpeg.exe"
  if command -v cygpath >/dev/null 2>&1; then
    win_zip="$(cygpath -w "$zip_path")"
    win_dest_exe="$(cygpath -w "$dest_dir/ffmpeg.exe")"
  fi

  mkdir -p "$dest_dir"
  # shellcheck disable=SC2016
  PPF_WIN_ZIP="$win_zip" PPF_WIN_DEST_EXE="$win_dest_exe" "$ps" -NoProfile -NonInteractive -Command '
    $ErrorActionPreference = "Stop"
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zipPath = $env:PPF_WIN_ZIP
    $destExe = $env:PPF_WIN_DEST_EXE
    $destDir = [System.IO.Path]::GetDirectoryName($destExe)
    if (-not [string]::IsNullOrEmpty($destDir) -and -not (Test-Path -LiteralPath $destDir)) {
      New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    }
    $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
    try {
      $matched = @($zip.Entries | Where-Object {
        ($_.FullName -replace "\\", "/") -match "^[^/]+/bin/ffmpeg\.exe$"
      })
      if ($matched.Count -ne 1) {
        [Console]::Error.WriteLine("expected exactly 1 */bin/ffmpeg.exe entry in $zipPath, found $($matched.Count)")
        exit 1
      }
      [System.IO.Compression.ZipFileExtensions]::ExtractToFile($matched[0], $destExe, $true)
    } finally {
      $zip.Dispose()
    }
  '
}

# 这两个 override **只给测试用**：本脚本要钉三个平台的产物，而任何一台开发机
# 只能原生跑其中一条分支。有了它们才能在一台机器上把三条分支的「下载 + 校验
# + 解包」都验一遍（#363 的反证就是这么做的）。
# 它们不削弱校验：override 只决定去取哪一个产物，取到的东西照样要过
# verify_sha256。最后那步 `ffmpeg -version` 在跨平台取件时必然失败（拿 Linux
# 的 ELF 在 Windows 上跑不动），那是预期的，不代表校验没通过。
OS="${PPF_FFMPEG_OS_OVERRIDE:-$(uname -s)}"
ARCH="${PPF_FFMPEG_ARCH_OVERRIDE:-$(uname -m)}"
FFMPEG_BIN="$DEST/ffmpeg"
case "$OS" in
  Darwin)
    URL="https://evermeet.cx/ffmpeg/ffmpeg-${FFMPEG_MAC_VER}.zip"
    echo "fetching pinned ffmpeg: ffmpeg-${FFMPEG_MAC_VER}.zip (evermeet.cx)"
    fetch "$URL" "$DEST/ffmpeg.zip"
    verify_sha256 "$DEST/ffmpeg.zip" "$FFMPEG_MAC_SHA256"
    # 该 zip 根下就是单个 `ffmpeg`，没有目录前缀。
    unzip -o "$DEST/ffmpeg.zip" -d "$DEST"
    rm "$DEST/ffmpeg.zip"
    ;;
  Linux)
    case "$ARCH" in
      x86_64)  TAR="$FFMPEG_LINUX_AMD64_TAR" ;;
      aarch64) TAR="$FFMPEG_LINUX_ARM64_TAR" ;;
      *) echo "unsupported Linux arch: $ARCH" >&2; exit 1 ;;
    esac
    echo "fetching ffmpeg: $TAR (FFmpeg-Builds latest, branch $FFMPEG_BTBN_BRANCH)"
    fetch_btbn "$TAR" "$DEST/ffmpeg.tar.xz"
    # ⚠️ BtbN/FFmpeg-Builds 的布局是 `<dir>/bin/ffmpeg`，**不是** johnvansickle 的
    # `<dir>/ffmpeg` —— 所以 strip 2 层且路径含 bin/。换源时最容易漏这条。
    if tar --version 2>/dev/null | grep -qi 'gnu tar'; then
      tar -xJf "$DEST/ffmpeg.tar.xz" --strip-components=2 -C "$DEST" --wildcards '*/bin/ffmpeg'
    else
      tar -xJf "$DEST/ffmpeg.tar.xz" --strip-components=2 -C "$DEST" '*/bin/ffmpeg'
    fi
    rm "$DEST/ffmpeg.tar.xz"
    ;;
  MINGW*|MSYS*|CYGWIN*)
    FFMPEG_BIN="$DEST/ffmpeg.exe"
    echo "fetching ffmpeg: $FFMPEG_WIN_ZIP (FFmpeg-Builds latest, branch $FFMPEG_BTBN_BRANCH)"
    fetch_btbn "$FFMPEG_WIN_ZIP" "$DEST/ffmpeg.zip"
    extract_win_ffmpeg "$DEST/ffmpeg.zip" "$DEST"
    rm "$DEST/ffmpeg.zip"
    ;;
  *)
    echo "unsupported OS: $OS" >&2; exit 1 ;;
esac

_FFMPEG_API_TOKEN=""
chmod +x "$FFMPEG_BIN" 2>/dev/null || true
env -u GITHUB_TOKEN -u GH_TOKEN -u _FFMPEG_API_TOKEN "$FFMPEG_BIN" -version | head -1
echo "ffmpeg installed at $DEST — set PPF_FFMPEG=$FFMPEG_BIN or add it to PATH."
