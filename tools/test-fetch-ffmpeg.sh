#!/usr/bin/env bash
# #2420：tools/fetch-ffmpeg.sh 纯离线行为单测与安全反证（纯 127.0.0.1 回环 HTTP mock + curl shim，不联网）。
#
# 覆盖：
#   Case A                 latest 404 → 回退 autobuild-*（跳过 draft/prerelease/缺 checksums/latest），
#                          精确选中 n9.1 非 shared lgpl 包（不被 gpl/lgpl-shared/n8.1 干扰），
#                          回环 API 与直连下载绝不携带真实令牌（禁重定向），
#                          校验 SHA256 后解压产出可执行 ffmpeg.exe（环境中无残留 token），无临时文件残留。
#   Case A-official-api    无 URL 覆盖走官方 api.github.com 端点（curl shim 模拟）：仅官方 API 请求带令牌，
#                          必须通过 `curl --config -` stdin 传递（绝不进 argv）、禁用 `-L` 自动重定向，
#                          所有 curl 调用首参 `-q`、含 `--globoff`、含 `--`（`-o` 在 `--` 前）且子进程环境零令牌，
#                          官方 HTTPS 下载启用 `--proto '=https' --proto-redir '=https' --max-redirs 5`
#                          并验证 `%{url_effective}` 终跳官方域名。
#   Case A-linux           Linux 分支（PPF_FFMPEG_OS_OVERRIDE=Linux + x86_64）latest 404 → 回退选中
#                          linux64-lgpl-9.1.tar.xz，校验 SHA256 后解压产出可执行 ffmpeg（无 token 残留）。
#   Case A-py              移除 jq，仅保留 python3 → 验证 Python JSON 回退解析跳过非官方/glob/编码点段 URL、
#                          命中同源点号分支（n9.1.1）并校验成功。
#   Case A-noparser        同时移除 jq/python3/python/py → fail-closed 非零退出。
#   Case B                 篡改兜底 release checksums.sha256 中 1 位十六进制字符 → fail-closed 非零退出，
#                          删掉临时 zip 且不残留 ffmpeg.exe。
#   Case C1                兜底 release 缺 checksums.sha256 → fail-closed 非零退出。
#   Case C2                兜底 release 缺匹配的 n9.1 非 shared lgpl 资产 → fail-closed 非零退出。
#   Case D                 主路径 latest 正常 200 → 直接成功且 API 请求数为 0（执行产物无 token 残留）。
#   Case D-tamper          主路径 latest 200 但校验和被篡改 → fail-closed 非零退出，不回退兜底（API 请求数为 0）。
#   Case A-bad-api-url     拒绝带 userinfo 的伪回环 API URL，未发任何请求。
#   Case Sec-*             验证自定义 HTTPS API、非目标仓库 API、非官方/非回环/点段/glob/百分号编码 Base/Asset URL 均在
#                          curl 前拦截；回环 302 重定向均在本地拒止不跟随（cross-origin=0）；官方下载终跳落入非官方域名
#                          fail-closed 删包退出。
#
# 用法: bash tools/test-fetch-ffmpeg.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SUT="${PPF_FETCH_FFMPEG_SCRIPT:-$ROOT/tools/fetch-ffmpeg.sh}"

if [ ! -f "$SUT" ]; then
  echo "missing target script: $SUT" >&2
  exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/ppass-fetch-ffmpeg-test.XXXXXX")"
SERVER_PID=""
# shellcheck disable=SC2329
cleanup() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

unset GITHUB_TOKEN GH_TOKEN

mkdir -p "$TMP/fixtures" "$TMP/results" "$TMP/work" "$TMP/bin-curl-shim"

# 构造本地回环 mock HTTP 服务（含 CONNECT/非本机代理拦截，确保绝不出网）。
cat >"$TMP/mock_server.py" <<'PY'
import hashlib
import io
import json
import os
import sys
import tarfile
import threading
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

tmp_dir = sys.argv[1]
port_file = os.path.join(tmp_dir, "port")
log_file = os.path.join(tmp_dir, "requests.jsonl")
fixtures_dir = os.path.join(tmp_dir, "fixtures")
log_lock = threading.Lock()


def mock_ffmpeg_body(tag: str) -> bytes:
    return (
        "#!/bin/sh\n"
        'if [ -n "${GITHUB_TOKEN:-}${GH_TOKEN:-}${_FFMPEG_API_TOKEN:-}" ]; then\n'
        '  echo "LEAKED_TOKEN_ENV" >&2\n'
        '  exit 99\n'
        'fi\n'
        f'echo "ffmpeg version n9.1-mock-{tag}"\n'
    ).encode("utf-8")


def make_zip(top_dir: str, tag: str) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zi = zipfile.ZipInfo(f"{top_dir}/bin/ffmpeg.exe")
        zi.external_attr = 0o755 << 16
        zf.writestr(zi, mock_ffmpeg_body(tag))
    return buf.getvalue()


def make_tar_xz(top_dir: str, tag: str) -> bytes:
    buf = io.BytesIO()
    body = mock_ffmpeg_body(tag)
    with tarfile.open(fileobj=buf, mode="w:xz") as tf:
        ti = tarfile.TarInfo(f"{top_dir}/bin/ffmpeg")
        ti.size = len(body)
        ti.mode = 0o755
        tf.addfile(ti, io.BytesIO(body))
    return buf.getvalue()


def flip_first_hex(hex_str: str) -> str:
    first = "1" if hex_str[0] != "1" else "2"
    return first + hex_str[1:]


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


ROUTES = {}
JSON_ROUTES = {}
REDIRECTS = {}

# ── Case A：latest 404 → autobuild-* 正常兜底（含干扰项，回环禁重定向直返 200） ──
A_BIN_NAME = "ffmpeg-n9.1-53-g1234567890-win64-lgpl-9.1.zip"
A_GPL_NAME = "ffmpeg-n9.1-53-g1234567890-win64-gpl-9.1.zip"
A_SHARED_NAME = "ffmpeg-n9.1-53-g1234567890-win64-lgpl-shared-9.1.zip"
A_OLD_NAME = "ffmpeg-n8.1.4-41-gabcdef1234-win64-lgpl-8.1.zip"
A_ZIP = make_zip("ffmpeg-n9.1-53-g1234567890-win64-lgpl-9.1", "case-a")
A_GPL_ZIP = make_zip("ffmpeg-n9.1-53-g1234567890-win64-gpl-9.1", "bad-gpl")
A_SHARED_ZIP = make_zip("ffmpeg-n9.1-53-g1234567890-win64-lgpl-shared-9.1", "bad-shared")
A_OLD_ZIP = make_zip("ffmpeg-n8.1.4-41-gabcdef1234-win64-lgpl-8.1", "bad-old")
A_SUMS = (
    f"{sha256_hex(A_GPL_ZIP)}  {A_GPL_NAME}\n"
    f"{sha256_hex(A_SHARED_ZIP)}  {A_SHARED_NAME}\n"
    f"{sha256_hex(A_OLD_ZIP)}  {A_OLD_NAME}\n"
    f"{sha256_hex(A_ZIP)}  {A_BIN_NAME}\n"
).encode("utf-8")
ROUTES[f"/case-a/dl/{A_BIN_NAME}"] = (200, "application/zip", A_ZIP)
ROUTES["/case-a/dl/checksums.sha256"] = (200, "text/plain", A_SUMS)

# ── Case A-official-api-auth 夹具（供 curl shim 返回官方 HTTPS 下载物） ──
OFF_ZIP = make_zip("ffmpeg-n9.1-53-g1234567890-win64-lgpl-9.1", "case-a-official")
OFF_SUMS = f"{sha256_hex(OFF_ZIP)}  {A_BIN_NAME}\n".encode("utf-8")
with open(os.path.join(fixtures_dir, "official.zip"), "wb") as fh:
    fh.write(OFF_ZIP)
with open(os.path.join(fixtures_dir, "official.sha256"), "wb") as fh:
    fh.write(OFF_SUMS)

# ── Case A-linux：Linux x86_64 latest 404 → autobuild-* 兜底（.tar.xz + 干扰项） ──
LIN_BIN_NAME = "ffmpeg-n9.1-53-g1234567890-linux64-lgpl-9.1.tar.xz"
LIN_GPL_NAME = "ffmpeg-n9.1-53-g1234567890-linux64-gpl-9.1.tar.xz"
LIN_SHARED_NAME = "ffmpeg-n9.1-53-g1234567890-linux64-lgpl-shared-9.1.tar.xz"
LIN_ARM_NAME = "ffmpeg-n9.1-53-g1234567890-linuxarm64-lgpl-9.1.tar.xz"
LIN_OLD_NAME = "ffmpeg-n8.1.4-41-gabcdef1234-linux64-lgpl-8.1.tar.xz"
LIN_TAR = make_tar_xz("ffmpeg-n9.1-53-g1234567890-linux64-lgpl-9.1", "case-a-linux")
LIN_SUMS = (
    f"{sha256_hex(b'bad-gpl')}  {LIN_GPL_NAME}\n"
    f"{sha256_hex(b'bad-shared')}  {LIN_SHARED_NAME}\n"
    f"{sha256_hex(b'bad-arm')}  {LIN_ARM_NAME}\n"
    f"{sha256_hex(b'bad-old')}  {LIN_OLD_NAME}\n"
    f"{sha256_hex(A_ZIP)}  {A_BIN_NAME}\n"
    f"{sha256_hex(LIN_TAR)}  {LIN_BIN_NAME}\n"
).encode("utf-8")
ROUTES[f"/case-a-linux/dl/{LIN_BIN_NAME}"] = (200, "application/x-xz", LIN_TAR)
ROUTES["/case-a-linux/dl/checksums.sha256"] = (200, "text/plain", LIN_SUMS)

# ── Case A-py：无 jq，python3 兜底 + 点号分支名 n9.1.1 + 跳过非官方 URL ──
APY_BIN_NAME = "ffmpeg-n9.1.1-5-gdeadbeef01-win64-lgpl-9.1.zip"
APY_ZIP = make_zip("ffmpeg-n9.1.1-5-gdeadbeef01-win64-lgpl-9.1", "case-a-py")
APY_SUMS = f"{sha256_hex(APY_ZIP)}  {APY_BIN_NAME}\n".encode("utf-8")
ROUTES[f"/case-a-py/dl/{APY_BIN_NAME}"] = (200, "application/zip", APY_ZIP)
ROUTES["/case-a-py/dl/checksums.sha256"] = (200, "text/plain", APY_SUMS)

# ── Case B：篡改兜底 checksums.sha256 1 个十六进制字符 ──
B_ZIP = make_zip("ffmpeg-n9.1-53-g1234567890-win64-lgpl-9.1", "case-b")
B_BAD_HASH = flip_first_hex(sha256_hex(B_ZIP))
B_SUMS = f"{B_BAD_HASH}  {A_BIN_NAME}\n".encode("utf-8")
ROUTES[f"/case-b/dl/{A_BIN_NAME}"] = (200, "application/zip", B_ZIP)
ROUTES["/case-b/dl/checksums.sha256"] = (200, "text/plain", B_SUMS)

# ── Case D：主路径 latest 正常 200 ──
D_NAME = "ffmpeg-n9.1-latest-win64-lgpl-9.1.zip"
D_ZIP = make_zip("ffmpeg-n9.1-latest-win64-lgpl-9.1", "case-d")
D_SUMS = f"{sha256_hex(D_ZIP)}  {D_NAME}\n".encode("utf-8")
ROUTES[f"/case-d/latest/{D_NAME}"] = (200, "application/zip", D_ZIP)
ROUTES["/case-d/latest/checksums.sha256"] = (200, "text/plain", D_SUMS)

# ── Case D-tamper：主路径 latest 200 但校验和被篡改 ──
DT_ZIP = make_zip("ffmpeg-n9.1-latest-win64-lgpl-9.1", "case-d-tamper")
DT_SUMS = f"{flip_first_hex(sha256_hex(DT_ZIP))}  {D_NAME}\n".encode("utf-8")
ROUTES[f"/case-d-tamper/latest/{D_NAME}"] = (200, "application/zip", DT_ZIP)
ROUTES["/case-d-tamper/latest/checksums.sha256"] = (200, "text/plain", DT_SUMS)


def build_json_routes(port: int, port2: int) -> None:
    base = f"http://127.0.0.1:{port}"
    JSON_ROUTES["/case-a/api/releases"] = [
        {
            "tag_name": "autobuild-2026-12-16-15-00",
            "draft": True,
            "prerelease": False,
            "assets": [
                {"name": "checksums.sha256", "browser_download_url": f"{base}/case-a/bad/sums"},
                {"name": A_BIN_NAME, "browser_download_url": f"{base}/case-a/bad/draft"},
            ],
        },
        {
            "tag_name": "autobuild-2026-12-16-14-50",
            "draft": False,
            "prerelease": True,
            "assets": [
                {"name": "checksums.sha256", "browser_download_url": f"{base}/case-a/bad/sums"},
                {"name": A_BIN_NAME, "browser_download_url": f"{base}/case-a/bad/pre"},
            ],
        },
        {
            "tag_name": "latest",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": "checksums.sha256", "browser_download_url": f"{base}/case-a/bad/sums"},
                {"name": A_BIN_NAME, "browser_download_url": f"{base}/case-a/bad/latest"},
            ],
        },
        {
            "tag_name": "autobuild-2026-12-16-14-05",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": A_BIN_NAME, "browser_download_url": f"{base}/case-a/bad/nosums"},
            ],
        },
        {
            "tag_name": "autobuild-2026-12-16-13-58",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": A_GPL_NAME, "browser_download_url": f"{base}/case-a/dl/{A_GPL_NAME}"},
                {"name": A_SHARED_NAME, "browser_download_url": f"{base}/case-a/dl/{A_SHARED_NAME}"},
                {"name": A_OLD_NAME, "browser_download_url": f"{base}/case-a/dl/{A_OLD_NAME}"},
                {"name": A_BIN_NAME, "browser_download_url": f"{base}/case-a/dl/{A_BIN_NAME}"},
                {"name": "checksums.sha256", "browser_download_url": f"{base}/case-a/dl/checksums.sha256"},
            ],
        },
    ]

    JSON_ROUTES["/case-a-linux/api/releases"] = [
        {
            "tag_name": "autobuild-2026-12-16-13-58",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": LIN_GPL_NAME, "browser_download_url": f"{base}/case-a-linux/dl/{LIN_GPL_NAME}"},
                {"name": LIN_SHARED_NAME, "browser_download_url": f"{base}/case-a-linux/dl/{LIN_SHARED_NAME}"},
                {"name": LIN_ARM_NAME, "browser_download_url": f"{base}/case-a-linux/dl/{LIN_ARM_NAME}"},
                {"name": LIN_OLD_NAME, "browser_download_url": f"{base}/case-a-linux/dl/{LIN_OLD_NAME}"},
                {"name": A_BIN_NAME, "browser_download_url": f"{base}/case-a-linux/dl/{A_BIN_NAME}"},
                {"name": LIN_BIN_NAME, "browser_download_url": f"{base}/case-a-linux/dl/{LIN_BIN_NAME}"},
                {"name": "checksums.sha256", "browser_download_url": f"{base}/case-a-linux/dl/checksums.sha256"},
            ],
        },
    ]

    JSON_ROUTES["/case-a-py/api/releases"] = [
        {
            "tag_name": "autobuild-2026-12-16-14-10",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": APY_BIN_NAME, "browser_download_url": f"https://attacker.example/bad/{APY_BIN_NAME}"},
                {"name": "checksums.sha256", "browser_download_url": "https://attacker.example/bad/checksums.sha256"},
            ],
        },
        {
            "tag_name": "autobuild-2026-12-16-14-08",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": APY_BIN_NAME, "browser_download_url": f"{base}/case-a-py/dl/{{bad}}/{APY_BIN_NAME}"},
                {"name": "checksums.sha256", "browser_download_url": f"{base}/case-a-py/dl/%2e%2e/checksums.sha256"},
            ],
        },
        {
            "tag_name": "autobuild-2026-12-16-13-58",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": APY_BIN_NAME, "browser_download_url": f"{base}/case-a-py/dl/{APY_BIN_NAME}"},
                {"name": "checksums.sha256", "browser_download_url": f"{base}/case-a-py/dl/checksums.sha256"},
            ],
        },
    ]

    JSON_ROUTES["/case-a-noparser/api/releases"] = JSON_ROUTES["/case-a-py/api/releases"]

    JSON_ROUTES["/case-b/api/releases"] = [
        {
            "tag_name": "autobuild-2026-12-16-13-58",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": A_BIN_NAME, "browser_download_url": f"{base}/case-b/dl/{A_BIN_NAME}"},
                {"name": "checksums.sha256", "browser_download_url": f"{base}/case-b/dl/checksums.sha256"},
            ],
        },
    ]

    JSON_ROUTES["/case-c1/api/releases"] = [
        {
            "tag_name": "autobuild-2026-12-16-13-58",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": A_BIN_NAME, "browser_download_url": f"{base}/case-c1/dl/{A_BIN_NAME}"},
            ],
        },
    ]

    JSON_ROUTES["/case-c2/api/releases"] = [
        {
            "tag_name": "autobuild-2026-12-16-13-58",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": A_GPL_NAME, "browser_download_url": f"{base}/case-c2/dl/{A_GPL_NAME}"},
                {"name": A_SHARED_NAME, "browser_download_url": f"{base}/case-c2/dl/{A_SHARED_NAME}"},
                {"name": A_OLD_NAME, "browser_download_url": f"{base}/case-c2/dl/{A_OLD_NAME}"},
                {"name": "checksums.sha256", "browser_download_url": f"{base}/case-c2/dl/checksums.sha256"},
            ],
        },
    ]

    JSON_ROUTES["/case-sec-untrusted-asset-url/api/releases"] = [
        {
            "tag_name": "autobuild-2026-12-16-13-58",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": A_BIN_NAME, "browser_download_url": f"https://attacker.example/FFmpeg-Builds/FFmpeg-Builds/releases/download/autobuild-2026-12-16-13-58/{A_BIN_NAME}"},
                {"name": "checksums.sha256", "browser_download_url": "https://attacker.example/FFmpeg-Builds/FFmpeg-Builds/releases/download/autobuild-2026-12-16-13-58/checksums.sha256"},
            ],
        },
    ]

    JSON_ROUTES["/case-sec-cross-origin-asset/api/releases"] = [
        {
            "tag_name": "autobuild-2026-12-16-13-58",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": A_BIN_NAME, "browser_download_url": f"http://127.0.0.1:{port2}/case-sec-cross-origin-asset/dl/{A_BIN_NAME}"},
                {"name": "checksums.sha256", "browser_download_url": f"http://127.0.0.1:{port2}/case-sec-cross-origin-asset/dl/checksums.sha256"},
            ],
        },
    ]

    REDIRECTS[f"/case-sec-loopback-redirect/dl/{A_BIN_NAME}"] = f"http://127.0.0.1:{port2}/escaped-fallback-redir"
    REDIRECTS[f"/case-sec-loopback-latest-redirect/latest/{D_NAME}"] = f"http://127.0.0.1:{port2}/escaped-latest-redir"

    JSON_ROUTES["/case-sec-loopback-redirect/api/releases"] = [
        {
            "tag_name": "autobuild-2026-12-16-13-58",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": A_BIN_NAME, "browser_download_url": f"{base}/case-sec-loopback-redirect/dl/{A_BIN_NAME}"},
                {"name": "checksums.sha256", "browser_download_url": f"{base}/case-sec-loopback-redirect/dl/checksums.sha256"},
            ],
        },
    ]
    JSON_ROUTES["/case-sec-loopback-latest-redirect/api/releases"] = []

    JSON_ROUTES["/case-sec-asset-glob/api/releases"] = [
        {
            "tag_name": "autobuild-2026-12-16-13-58",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": A_BIN_NAME, "browser_download_url": f"{base}/case-sec-asset-glob/dl/{{a,b}}.zip"},
                {"name": "checksums.sha256", "browser_download_url": f"{base}/case-sec-asset-glob/dl/checksums.sha256"},
            ],
        },
    ]

    JSON_ROUTES["/case-d/api/releases"] = JSON_ROUTES["/case-a-py/api/releases"]
    JSON_ROUTES["/case-d-tamper/api/releases"] = JSON_ROUTES["/case-a-py/api/releases"]


def record(entry: dict) -> None:
    line = json.dumps(entry, ensure_ascii=False) + "\n"
    with log_lock:
        with open(log_file, "a", encoding="utf-8") as fh:
            fh.write(line)


class MockHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        return

    def _send_bytes(self, code: int, ctype: str, data: bytes, extra_headers=None) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        if data:
            self.wfile.write(data)

    def do_CONNECT(self) -> None:
        record({"event": "proxy_blocked", "method": "CONNECT", "path": self.path})
        self._send_bytes(403, "text/plain", b"offline test proxy blocked")

    def do_GET(self) -> None:
        auth = self.headers.get("Authorization")
        if not self.path.startswith("/"):
            record({"event": "proxy_blocked", "method": "GET", "path": self.path, "auth": auth})
            self._send_bytes(403, "text/plain", b"offline test proxy blocked")
            return

        record({"event": "http", "method": "GET", "path": self.path, "auth": auth})

        if self.path in REDIRECTS:
            target = REDIRECTS[self.path]
            loc = target if target.startswith("http://") else f"http://127.0.0.1:{self.server.server_port}{target}"
            self._send_bytes(302, "text/plain", b"redirect", {"Location": loc})
            return

        if self.path in JSON_ROUTES:
            body = json.dumps(JSON_ROUTES[self.path]).encode("utf-8")
            self._send_bytes(200, "application/json", body)
            return

        if self.path in ROUTES:
            code, ctype, data = ROUTES[self.path]
            self._send_bytes(code, ctype, data)
            return

        self._send_bytes(404, "text/plain", b"not found")


class CrossOriginHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        return

    def do_GET(self) -> None:
        record({"event": "cross_origin_hit", "method": "GET", "path": self.path})
        body = b"cross-origin-should-never-be-hit"
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)


class ReusableServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


server2 = ReusableServer(("127.0.0.1", 0), CrossOriginHandler)
port2 = server2.server_address[1]
t2 = threading.Thread(target=server2.serve_forever, daemon=True)
t2.start()

server = ReusableServer(("127.0.0.1", 0), MockHandler)
port = server.server_address[1]
build_json_routes(port, port2)
with open(port_file, "w", encoding="utf-8") as fh:
    fh.write(f"{port}\n")
server.serve_forever()
PY

python3 -B -I "$TMP/mock_server.py" "$TMP" &
SERVER_PID=$!

for _ in $(seq 1 50); do
  if [ -s "$TMP/port" ]; then
    break
  fi
  sleep 0.1
done
if [ ! -s "$TMP/port" ]; then
  echo "mock HTTP server failed to start" >&2
  exit 1
fi
PORT="$(tr -d '\r\n' <"$TMP/port")"

# 构造官方 API 路径专用 curl shim（只用于官方端点离线行为与环境变量/参数审计，绝对不联网）。
cat >"$TMP/bin-curl-shim/curl" <<'PY'
#!/usr/bin/env python3
import json
import os
import sys

argv = sys.argv[1:]
out_path = None
write_out = ""
url = None
has_config_stdin = False
after_double_dash = False
i = 0
while i < len(argv):
    a = argv[i]
    if after_double_dash:
        url = a
        i += 1
        continue
    if a == "--":
        after_double_dash = True
        i += 1
        continue
    if a in ("-o", "--output") and i + 1 < len(argv):
        out_path = argv[i + 1]
        i += 2
        continue
    if a in ("-K", "--config") and i + 1 < len(argv):
        if argv[i + 1] == "-":
            has_config_stdin = True
        i += 2
        continue
    if a in ("-w", "--write-out") and i + 1 < len(argv):
        write_out = argv[i + 1]
        i += 2
        continue
    if a in ("-H", "--header", "--retry", "--retry-delay", "--proto", "--proto-redir", "--max-redirs") and i + 1 < len(argv):
        i += 2
        continue
    if a.startswith("http://") or a.startswith("https://"):
        url = a
    i += 1

stdin_data = sys.stdin.read() if has_config_stdin else ""
leaked_env = {
    k: os.environ[k]
    for k in ("GITHUB_TOKEN", "GH_TOKEN", "_FFMPEG_API_TOKEN")
    if k in os.environ
}
log_path = os.environ["PPF_CURL_SHIM_LOG"]
with open(log_path, "a", encoding="utf-8") as fh:
    fh.write(json.dumps({
        "url": url,
        "argv": argv,
        "stdin": stdin_data,
        "leaked_env": leaked_env,
    }, ensure_ascii=False) + "\n")

if not url or not out_path:
    sys.exit(3 if after_double_dash and not out_path else 22)


def emit_write_out(code: int, effective_url: str) -> None:
    if write_out:
        rendered = (
            write_out
            .replace("%{http_code}", str(code))
            .replace("%{url_effective}", effective_url)
        )
        sys.stdout.write(rendered)
        sys.stdout.flush()


official_api = "https://api.github.com/repos/FFmpeg-Builds/FFmpeg-Builds/releases?per_page=10"
official_bin = "https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/autobuild-2026-12-16-13-58/ffmpeg-n9.1-53-g1234567890-win64-lgpl-9.1.zip"
official_sums = "https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/autobuild-2026-12-16-13-58/checksums.sha256"
effective_dl = os.environ.get(
    "PPF_CURL_SHIM_EFFECTIVE_URL",
    "https://release-assets.githubusercontent.com/github-production-release-asset/292087234/mock?rsct=application%2Foctet-stream",
)

if url == official_api:
    payload = [
        {
            "tag_name": "autobuild-2026-12-16-13-58",
            "draft": False,
            "prerelease": False,
            "assets": [
                {"name": "ffmpeg-n9.1-53-g1234567890-win64-lgpl-9.1.zip", "browser_download_url": official_bin},
                {"name": "checksums.sha256", "browser_download_url": official_sums},
            ],
        }
    ]
    with open(out_path, "w", encoding="utf-8") as fh:
        json.dump(payload, fh)
    emit_write_out(200, official_api)
    sys.exit(0)

fixtures = os.environ["PPF_CURL_SHIM_FIXTURES"]
if url == official_bin:
    with open(os.path.join(fixtures, "official.zip"), "rb") as src, open(out_path, "wb") as dst:
        dst.write(src.read())
    emit_write_out(200, effective_dl)
    sys.exit(0)

if url == official_sums:
    with open(os.path.join(fixtures, "official.sha256"), "rb") as src, open(out_path, "wb") as dst:
        dst.write(src.read())
    emit_write_out(200, effective_dl)
    sys.exit(0)

emit_write_out(404, url)
sys.exit(22)
PY
chmod +x "$TMP/bin-curl-shim/curl"

# 构造受限 PATH 工具目录（不带 jq / 不带任何 JSON 解析器）。
mkdir -p "$TMP/bin-no-jq" "$TMP/bin-no-parser"
for cmd in bash sh curl unzip awk sed tr wc cut head chmod mkdir rm dirname basename uname sha256sum shasum env cat mktemp printf grep tar xz; do
  resolved="$(command -v "$cmd" 2>/dev/null || true)"
  if [ -n "$resolved" ] && [ -x "$resolved" ]; then
    ln -sf "$resolved" "$TMP/bin-no-jq/$cmd"
    ln -sf "$resolved" "$TMP/bin-no-parser/$cmd"
  fi
done
PY3_BIN="$(command -v python3 2>/dev/null || true)"
if [ -z "$PY3_BIN" ]; then
  echo "python3 missing for Case A-py" >&2
  exit 1
fi
ln -sf "$PY3_BIN" "$TMP/bin-no-jq/python3"

run_case() {
  local name="$1" token="$2" path_override="$3" api_override="${4:-}" base_override="${5:-}" os_override="${6:-MINGW64_NT-10.0}" pre_exported_copy="${7:-}"
  local dest="$TMP/work/$name/dest"
  local out_file="$TMP/results/$name.out"
  local rc_file="$TMP/results/$name.rc"
  local proxy="http://127.0.0.1:${PORT}"

  mkdir -p "$dest"
  local -a cmd=(
    env
    -u GITHUB_TOKEN
    -u GH_TOKEN
    -u _FFMPEG_API_TOKEN
    "PPF_FFMPEG_FORCE_FETCH=1"
    "PPF_FFMPEG_OS_OVERRIDE=${os_override}"
    "PPF_FFMPEG_ARCH_OVERRIDE=x86_64"
    "HTTP_PROXY=${proxy}"
    "HTTPS_PROXY=${proxy}"
    "ALL_PROXY=${proxy}"
    "http_proxy=${proxy}"
    "https_proxy=${proxy}"
    "all_proxy=${proxy}"
    "NO_PROXY=127.0.0.1,localhost"
    "no_proxy=127.0.0.1,localhost"
  )
  if [ "$base_override" = "__UNSET__" ]; then
    cmd+=(-u PPF_FFMPEG_BTBN_BASE)
  else
    cmd+=("PPF_FFMPEG_BTBN_BASE=${base_override:-http://127.0.0.1:${PORT}/${name}/latest}")
  fi
  if [ "$api_override" = "__UNSET__" ]; then
    cmd+=(-u PPF_FFMPEG_BTBN_API_URL)
  else
    cmd+=("PPF_FFMPEG_BTBN_API_URL=${api_override:-http://127.0.0.1:${PORT}/${name}/api/releases}")
  fi
  if [ -n "$token" ]; then
    cmd+=("GITHUB_TOKEN=${token}")
  fi
  if [ -n "$pre_exported_copy" ]; then
    cmd+=("_FFMPEG_API_TOKEN=${pre_exported_copy}")
  fi
  if [ -n "$path_override" ]; then
    cmd+=("PATH=${path_override}")
  fi

  local rc=0
  "${cmd[@]}" bash "$SUT" "$dest" >"$out_file" 2>&1 || rc=$?
  printf '%s\n' "$rc" >"$rc_file"
}

run_official_api_case() {
  local name="case-a-official-api-auth"
  local dest="$TMP/work/$name/dest"
  local out_file="$TMP/results/$name.out"
  local rc_file="$TMP/results/$name.rc"
  mkdir -p "$dest"
  local rc=0
  env \
    -u PPF_FFMPEG_BTBN_BASE \
    -u PPF_FFMPEG_BTBN_API_URL \
    "PPF_FFMPEG_FORCE_FETCH=1" \
    "PPF_FFMPEG_OS_OVERRIDE=MINGW64_NT-10.0" \
    "PPF_FFMPEG_ARCH_OVERRIDE=x86_64" \
    "GITHUB_TOKEN=test-secret-official-token" \
    "GH_TOKEN=test-secret-gh-token" \
    "_FFMPEG_API_TOKEN=pre-exported-canary" \
    "PPF_CURL_SHIM_LOG=$TMP/curl-shim-calls.jsonl" \
    "PPF_CURL_SHIM_FIXTURES=$TMP/fixtures" \
    "PATH=$TMP/bin-curl-shim:$PATH" \
    bash "$SUT" "$dest" >"$out_file" 2>&1 || rc=$?
  printf '%s\n' "$rc" >"$rc_file"
}

run_official_bad_redir_case() {
  local name="case-sec-official-bad-redir"
  local dest="$TMP/work/$name/dest"
  local out_file="$TMP/results/$name.out"
  local rc_file="$TMP/results/$name.rc"
  mkdir -p "$dest"
  local rc=0
  env \
    -u PPF_FFMPEG_BTBN_BASE \
    -u PPF_FFMPEG_BTBN_API_URL \
    -u GH_TOKEN \
    -u GITHUB_TOKEN \
    -u _FFMPEG_API_TOKEN \
    "PPF_FFMPEG_FORCE_FETCH=1" \
    "PPF_FFMPEG_OS_OVERRIDE=MINGW64_NT-10.0" \
    "PPF_FFMPEG_ARCH_OVERRIDE=x86_64" \
    "PPF_CURL_SHIM_LOG=$TMP/curl-shim-bad-redir.jsonl" \
    "PPF_CURL_SHIM_FIXTURES=$TMP/fixtures" \
    "PPF_CURL_SHIM_EFFECTIVE_URL=https://evil.example/payload.zip" \
    "PATH=$TMP/bin-curl-shim:$PATH" \
    bash "$SUT" "$dest" >"$out_file" 2>&1 || rc=$?
  printf '%s\n' "$rc" >"$rc_file"
}

# 并行执行全部离线用例（只 wait 用例 PID，不 wait mock HTTP 服务本身；单组 404 retry 约 10s）。
# 为 case-c1 预置既有 releases.json，验证回退失败不会覆盖或删除调用方目录里的同名文件。
mkdir -p "$TMP/work/case-c1/dest"
printf 'caller-existing-file\n' >"$TMP/work/case-c1/dest/releases.json"

CASE_PIDS=()
run_case "case-a" "test-secret-token-case-a" "" "" "" "MINGW64_NT-10.0" "pre-exported-canary" &
CASE_PIDS+=("$!")
run_official_api_case &
CASE_PIDS+=("$!")
run_case "case-a-linux" "test-secret-token-case-a-linux" "" "" "" "Linux" &
CASE_PIDS+=("$!")
run_case "case-a-py" "" "$TMP/bin-no-jq" &
CASE_PIDS+=("$!")
run_case "case-a-noparser" "" "$TMP/bin-no-parser" &
CASE_PIDS+=("$!")
run_case "case-b" "" "" &
CASE_PIDS+=("$!")
run_case "case-c1" "" "" &
CASE_PIDS+=("$!")
run_case "case-c2" "" "" &
CASE_PIDS+=("$!")
run_case "case-d" "test-secret-token-case-d" "" "" "" "MINGW64_NT-10.0" "pre-exported-canary" &
CASE_PIDS+=("$!")
run_case "case-d-tamper" "" "" &
CASE_PIDS+=("$!")
run_case "case-a-bad-api-url" "test-secret-token-bad-url" "" "http://localhost:secret@127.0.0.1:${PORT}/case-a-bad-api-url/api/releases" &
CASE_PIDS+=("$!")
run_case "case-sec-custom-https-api" "test-secret-token-custom-api" "" "https://attacker.example/repos/FFmpeg-Builds/FFmpeg-Builds/releases" &
CASE_PIDS+=("$!")
run_case "case-sec-other-repo-api" "test-secret-token-other-repo" "" "https://api.github.com/repos/other/repo/releases" &
CASE_PIDS+=("$!")
run_case "case-sec-base-http" "" "" "" "http://attacker.example/latest" &
CASE_PIDS+=("$!")
run_case "case-sec-base-userinfo" "" "" "" "http://127.0.0.1:secret@attacker.example/latest" &
CASE_PIDS+=("$!")
run_case "case-sec-base-host" "" "" "" "https://evil.example/FFmpeg-Builds/FFmpeg-Builds/releases/download/latest" &
CASE_PIDS+=("$!")
run_case "case-sec-base-dotseg" "" "" "" "http://127.0.0.1:${PORT}/a/../latest" &
CASE_PIDS+=("$!")
run_case "case-sec-untrusted-asset-url" "" "" &
CASE_PIDS+=("$!")
run_case "case-sec-cross-origin-asset" "" "" &
CASE_PIDS+=("$!")
run_case "case-sec-loopback-redirect" "" "" &
CASE_PIDS+=("$!")
run_case "case-sec-loopback-latest-redirect" "" "" &
CASE_PIDS+=("$!")
run_case "case-sec-base-glob-brace" "" "" "" "http://127.0.0.1:${PORT}/{a,b}/latest" &
CASE_PIDS+=("$!")
run_case "case-sec-base-glob-bracket" "" "" "" "http://127.0.0.1:${PORT}/[1-2]/latest" &
CASE_PIDS+=("$!")
run_case "case-sec-base-pct-dot" "" "" "" "http://127.0.0.1:${PORT}/a/%2e%2e/latest" &
CASE_PIDS+=("$!")
run_case "case-sec-base-pct-slash" "" "" "" "http://127.0.0.1:${PORT}/a%2Fb/latest" &
CASE_PIDS+=("$!")
run_case "case-sec-base-backslash" "" "" "" "http://127.0.0.1:${PORT}/a\\b/latest" &
CASE_PIDS+=("$!")
run_case "case-sec-api-glob" "test-secret-token-api-glob" "" "https://api.github.com/repos/FFmpeg-Builds/FFmpeg-Builds/releases?per_page={1,2}" &
CASE_PIDS+=("$!")
run_case "case-sec-asset-glob" "" "" &
CASE_PIDS+=("$!")
run_official_bad_redir_case &
CASE_PIDS+=("$!")

for pid in "${CASE_PIDS[@]}"; do
  wait "$pid" || true
done

FAIL=0
ok() { printf '  ✅ %s\n' "$1"; }
ko() { printf '  ❌ %s\n' "$1"; FAIL=1; }

read_rc() { tr -d '\r\n' <"$TMP/results/$1.rc"; }

# ── 验证执行产物与退出码 ──────────────────────────────────────────────
echo "==> 1. 行为断言（退出码、产物、残留清理、安全拒错）"

rc_a="$(read_rc case-a)"
dest_a="$TMP/work/case-a/dest"
if [ "$rc_a" -eq 0 ] && [ -x "$dest_a/ffmpeg.exe" ] && "$dest_a/ffmpeg.exe" -version | grep -q 'n9\.1-mock-case-a'; then
  if [ -z "$(find "$dest_a" -maxdepth 1 \( -name 'ffmpeg.zip' -o -name 'checksums.sha256' -o -name 'releases.json' -o -name '.ppass-ffmpeg-*' \))" ]; then
    ok "Case A：latest 404 自动回退选中唯一 n9.1 lgpl 包，校验解压成功且无残留"
  else
    ko "Case A：dest 存在未清理临时文件：$(find "$dest_a" -maxdepth 1 -mindepth 1 | tr '\n' ' ')"
  fi
else
  ko "Case A：期望成功产出 case-a 可执行文件（rc=${rc_a}）：$(tail -n 10 "$TMP/results/case-a.out" | tr '\n' ' ')"
fi

rc_off="$(read_rc case-a-official-api-auth)"
dest_off="$TMP/work/case-a-official-api-auth/dest"
if [ "$rc_off" -eq 0 ] && [ -x "$dest_off/ffmpeg.exe" ] && "$dest_off/ffmpeg.exe" -version | grep -q 'n9\.1-mock-case-a-official'; then
  if shim_msg="$(python3 -B -I - "$TMP/curl-shim-calls.jsonl" <<'PY'
import json, sys

calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
secret = "test-secret-official-token"
api_calls = [c for c in calls if (c.get("url") or "").startswith("https://api.github.com/")]
dl_calls = [c for c in calls if "/releases/download/autobuild-" in (c.get("url") or "")]
errs = []

if len(api_calls) != 1:
    errs.append(f"expected 1 official API call, got {len(api_calls)}")
else:
    argv = api_calls[0]["argv"]
    stdin = api_calls[0]["stdin"]
    if not argv or argv[0] != "-q":
        errs.append(f"official API call must pass -q as first curl arg to ignore .curlrc, got {argv}")
    if "--config" not in argv or "-" not in argv:
        errs.append(f"official API call missing --config - : {argv}")
    if any(secret in a or "Authorization" in a for a in argv):
        errs.append(f"token or Authorization leaked into curl argv: {argv}")
    for a in argv:
        if a == "--location" or (a.startswith("-") and not a.startswith("--") and "L" in a[1:]):
            errs.append(f"official API call must disable -L/--location redirect, got {argv}")
    if f'header = "Authorization: Bearer {secret}"' not in stdin:
        errs.append(f"official API call missing Bearer header on stdin: {stdin!r}")

for c in calls:
    argv = c["argv"]
    if not argv or argv[0] != "-q":
        errs.append(f"curl call must pass -q as first arg: {argv}")
    if "--globoff" not in argv:
        errs.append(f"curl call missing --globoff: {argv}")
    if "--" not in argv or c.get("url") not in argv:
        errs.append(f"curl call missing -- separator before URL: {argv}")
    elif argv.index("--") >= argv.index(c["url"]):
        errs.append(f"URL appeared before -- separator: {argv}")
    if "-o" not in argv or argv.index("-o") >= argv.index("--"):
        errs.append(f"-o must precede -- separator: {argv}")
    if c.get("leaked_env"):
        errs.append(f"token env leaked into curl child process: {c['leaked_env']} for {c.get('url')}")

if len(dl_calls) != 2:
    errs.append(f"expected 2 official autobuild download calls, got {len(dl_calls)}")
else:
    for c in dl_calls:
        argv = c["argv"]
        if secret in " ".join(argv) or "--config" in argv or secret in c["stdin"]:
            errs.append(f"token leaked into asset/checksum download call: {c}")
        if "--proto" not in argv or argv[argv.index("--proto") + 1] != "=https":
            errs.append(f"official download missing --proto '=https': {argv}")
        if "--proto-redir" not in argv or argv[argv.index("--proto-redir") + 1] != "=https":
            errs.append(f"official download missing --proto-redir '=https': {argv}")
        if "--max-redirs" not in argv or argv[argv.index("--max-redirs") + 1] != "5":
            errs.append(f"official download missing --max-redirs 5: {argv}")

if errs:
    print("; ".join(errs))
    sys.exit(1)
print("official api --config - stdin auth, -q/--globoff/--proto-redir/--, and 0 child env/argv/redirect/asset leaks verified")
PY
)"; then
  ok "Case A-official-api-auth：${shim_msg}"
else
  ko "Case A-official-api-auth：官方 API 凭据/重定向审计失败：${shim_msg}"
fi
else
  ko "Case A-official-api-auth：官方端点回退流程失败（rc=${rc_off}）：$(tail -n 10 "$TMP/results/case-a-official-api-auth.out" | tr '\n' ' ')"
fi

rc_lin="$(read_rc case-a-linux)"
dest_lin="$TMP/work/case-a-linux/dest"
if [ "$rc_lin" -eq 0 ] && [ -x "$dest_lin/ffmpeg" ] && "$dest_lin/ffmpeg" -version | grep -q 'n9\.1-mock-case-a-linux'; then
  if [ -z "$(find "$dest_lin" -maxdepth 1 \( -name 'ffmpeg.tar.xz' -o -name 'checksums.sha256' -o -name 'releases.json' -o -name '.ppass-ffmpeg-*' \))" ]; then
    ok "Case A-linux：Linux 分支 latest 404 回退选中唯一 linux64-lgpl-9.1.tar.xz 并解压成功"
  else
    ko "Case A-linux：dest 存在未清理临时文件：$(find "$dest_lin" -maxdepth 1 -mindepth 1 | tr '\n' ' ')"
  fi
else
  ko "Case A-linux：Linux 分支回退失败（rc=${rc_lin}）：$(tail -n 10 "$TMP/results/case-a-linux.out" | tr '\n' ' ')"
fi

rc_apy="$(read_rc case-a-py)"
dest_apy="$TMP/work/case-a-py/dest"
if [ "$rc_apy" -eq 0 ] && [ -x "$dest_apy/ffmpeg.exe" ] && "$dest_apy/ffmpeg.exe" -version | grep -q 'n9\.1-mock-case-a-py'; then
  ok "Case A-py：无 jq 时 python3 回退跳过非官方资产 URL 并命中 n9.1.1 点号分支"
else
  ko "Case A-py：无 jq 回退解析失败（rc=${rc_apy}）：$(tail -n 10 "$TMP/results/case-a-py.out" | tr '\n' ' ')"
fi

rc_noparser="$(read_rc case-a-noparser)"
dest_noparser="$TMP/work/case-a-noparser/dest"
if [ "$rc_noparser" -ne 0 ] && [ ! -e "$dest_noparser/ffmpeg.exe" ] && [ ! -e "$dest_noparser/ffmpeg.zip" ]; then
  ok "Case A-noparser：无可用 JSON 解析器时 fail-closed 非零退出（rc=${rc_noparser}）"
else
  ko "Case A-noparser：缺少 JSON 解析器却未安全失败（rc=${rc_noparser}）"
fi

rc_b="$(read_rc case-b)"
dest_b="$TMP/work/case-b/dest"
if [ "$rc_b" -ne 0 ] && grep -q 'SHA256 MISMATCH' "$TMP/results/case-b.out" && [ ! -e "$dest_b/ffmpeg.zip" ] && [ ! -e "$dest_b/ffmpeg.exe" ]; then
  ok "Case B：校验和篡改 1 位 fail-closed 非零退出并清理临时文件（rc=${rc_b}）"
else
  ko "Case B：校验和篡改未正确 fail-closed（rc=${rc_b}）：$(tail -n 10 "$TMP/results/case-b.out" | tr '\n' ' ')"
fi

rc_c1="$(read_rc case-c1)"
dest_c1="$TMP/work/case-c1/dest"
if [ "$rc_c1" -ne 0 ] && [ ! -e "$dest_c1/ffmpeg.zip" ] && [ ! -e "$dest_c1/ffmpeg.exe" ] && [ -f "$dest_c1/releases.json" ] && [ "$(cat "$dest_c1/releases.json")" = "caller-existing-file" ] && [ -z "$(find "$dest_c1" -maxdepth 1 -name '.ppass-ffmpeg-*')" ]; then
  ok "Case C1：兜底 release 缺 checksums.sha256 时 fail-closed 非零退出且保留原有 releases.json（rc=${rc_c1}）"
else
  ko "Case C1：缺 checksums.sha256 未安全失败或误删现有文件（rc=${rc_c1}）"
fi

rc_c2="$(read_rc case-c2)"
dest_c2="$TMP/work/case-c2/dest"
if [ "$rc_c2" -ne 0 ] && [ ! -e "$dest_c2/ffmpeg.zip" ] && [ ! -e "$dest_c2/ffmpeg.exe" ]; then
  ok "Case C2：兜底 release 缺匹配 n9.1 lgpl 资产时 fail-closed 非零退出（rc=${rc_c2}）"
else
  ko "Case C2：缺匹配资产却未安全失败（rc=${rc_c2}）"
fi

rc_d="$(read_rc case-d)"
dest_d="$TMP/work/case-d/dest"
if [ "$rc_d" -eq 0 ] && [ -x "$dest_d/ffmpeg.exe" ] && "$dest_d/ffmpeg.exe" -version | grep -q 'n9\.1-mock-case-d'; then
  ok "Case D：主路径 latest 200 直接成功"
else
  ko "Case D：主路径 latest 200 失败（rc=${rc_d}）：$(tail -n 10 "$TMP/results/case-d.out" | tr '\n' ' ')"
fi

rc_dt="$(read_rc case-d-tamper)"
dest_dt="$TMP/work/case-d-tamper/dest"
if [ "$rc_dt" -ne 0 ] && grep -q 'SHA256 MISMATCH' "$TMP/results/case-d-tamper.out" && [ ! -e "$dest_dt/ffmpeg.zip" ] && [ ! -e "$dest_dt/ffmpeg.exe" ]; then
  ok "Case D-tamper：主路径 latest 校验和被篡改时直接 fail-closed，未静默降级（rc=${rc_dt}）"
else
  ko "Case D-tamper：主路径校验和被篡改未按预期失败（rc=${rc_dt}）"
fi

for sec_case in \
  "case-a-bad-api-url:拒绝带 userinfo 的伪回环 API URL" \
  "case-sec-custom-https-api:拒绝自定义 HTTPS API URL" \
  "case-sec-other-repo-api:拒绝非目标仓库的 api.github.com URL" \
  "case-sec-base-http:拒绝非回环 HTTP PPF_FFMPEG_BTBN_BASE" \
  "case-sec-base-userinfo:拒绝带 userinfo 的 PPF_FFMPEG_BTBN_BASE" \
  "case-sec-base-host:拒绝非官方 HTTPS host 的 PPF_FFMPEG_BTBN_BASE" \
  "case-sec-base-dotseg:拒绝包含路径点段 (/../) 的 PPF_FFMPEG_BTBN_BASE" \
  "case-sec-untrusted-asset-url:拒绝回退 JSON 中的非官方资产下载地址" \
  "case-sec-cross-origin-asset:拒绝回退 JSON 中的跨源回环端口地址" \
  "case-sec-loopback-redirect:拒绝回退回环下载返回 302 重定向（不跟随跳转）" \
  "case-sec-loopback-latest-redirect:拒绝回环 latest 主路径返回 302 重定向且不回退" \
  "case-sec-base-glob-brace:拒绝路径含 curl glob {a,b} 的 PPF_FFMPEG_BTBN_BASE" \
  "case-sec-base-glob-bracket:拒绝路径含 curl glob [1-2] 的 PPF_FFMPEG_BTBN_BASE" \
  "case-sec-base-pct-dot:拒绝路径含 %2e%2e 的 PPF_FFMPEG_BTBN_BASE" \
  "case-sec-base-pct-slash:拒绝路径含 %2F 的 PPF_FFMPEG_BTBN_BASE" \
  "case-sec-base-backslash:拒绝路径含反斜杠的 PPF_FFMPEG_BTBN_BASE" \
  "case-sec-api-glob:拒绝查询串含 {1,2} 的 PPF_FFMPEG_BTBN_API_URL" \
  "case-sec-asset-glob:拒绝回退 JSON 中含 {a,b} 的资产 URL" \
  "case-sec-official-bad-redir:拒绝官方下载终跳落入非白名单域名（fail-closed）"
do
  cname="${sec_case%%:*}"
  cdesc="${sec_case#*:}"
  crc="$(read_rc "$cname")"
  cdest="$TMP/work/$cname/dest"
  if [ "$crc" -ne 0 ] && [ ! -e "$cdest/ffmpeg.exe" ] && [ ! -e "$cdest/ffmpeg.zip" ] && [ -z "$(find "$cdest" -maxdepth 1 -name '.ppass-ffmpeg-*')" ]; then
    if [ "$cname" = "case-sec-official-bad-redir" ] && ! grep -q 'refusing untrusted redirect target' "$TMP/results/$cname.out"; then
      ko "${cname}：${cdesc} 缺少明确的终跳域名拒绝日志（rc=${crc}）"
    else
      ok "${cname}：${cdesc}（rc=${crc}）"
    fi
  else
    ko "${cname}：${cdesc} 未安全失败（rc=${crc}）"
  fi
done

# ── 验证请求日志（API 零调用、token 隔离、无干扰项请求、无外网尝试） ──
echo "==> 2. 请求审计（API 调用数、token 边界、无外网请求）"
if audit_msg="$(python3 -B -I - "$TMP/requests.jsonl" <<'PY'
import json, sys

rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
errs = []

blocked = [r for r in rows if r.get("event") == "proxy_blocked"]
if blocked:
    errs.append(f"detected external network attempts blocked by offline proxy: {blocked[:3]}")

cross_hits = [r for r in rows if r.get("event") == "cross_origin_hit"]
if cross_hits:
    errs.append(f"detected out-of-bounds cross-origin loopback connection attempts: {cross_hits}")

http_rows = [r for r in rows if r.get("event") == "http"]

api_a = [r for r in http_rows if r["path"] == "/case-a/api/releases"]
if len(api_a) != 1:
    errs.append(f"Case A API call count expected 1, got {len(api_a)}")
elif api_a[0].get("auth") is not None:
    errs.append(f"Case A loopback API must NOT receive real token, got {api_a[0].get('auth')!r}")

api_lin = [r for r in http_rows if r["path"] == "/case-a-linux/api/releases"]
if len(api_lin) != 1:
    errs.append(f"Case A-linux API call count expected 1, got {len(api_lin)}")
elif api_lin[0].get("auth") is not None:
    errs.append(f"Case A-linux loopback API must NOT receive real token, got {api_lin[0].get('auth')!r}")

for r in http_rows:
    p = r["path"]
    if r.get("auth") is not None:
        errs.append(f"Authorization header sent to loopback mock endpoint {p}: {r.get('auth')!r}")
    if p.startswith("/case-a/") and any(bad in p for bad in ("-gpl-", "-lgpl-shared-", "n8.1", "/case-a/bad/")):
        errs.append(f"Unexpected request to Case A distractor/draft/prerelease asset: {p}")
    if p.startswith("/case-a-linux/") and any(bad in p for bad in ("-gpl-", "-lgpl-shared-", "linuxarm64", "win64", "n8.1")):
        errs.append(f"Unexpected request to Case A-linux distractor asset: {p}")
    if p.startswith(("/case-sec-base-http/", "/case-sec-base-userinfo/", "/case-sec-base-host/", "/a/", "/latest/", "/{a,b}/", "/[1-2]/", "/a%2Fb/", "/a\\b/", "/case-sec-asset-glob/dl/", "/case-a-py/dl/{bad}/", "/case-a-py/dl/%2e%2e/")):
        errs.append(f"Untrusted or glob/encoded URL should fail before HTTP requests, got {p}")

for must_hit in (
    "/case-a/dl/ffmpeg-n9.1-53-g1234567890-win64-lgpl-9.1.zip",
    "/case-a/dl/checksums.sha256",
    "/case-a-linux/dl/ffmpeg-n9.1-53-g1234567890-linux64-lgpl-9.1.tar.xz",
    "/case-a-linux/dl/checksums.sha256",
):
    if not any(r["path"] == must_hit for r in http_rows):
        errs.append(f"Expected download path not hit: {must_hit}")

if any(r["path"] == "/case-sec-loopback-latest-redirect/api/releases" for r in http_rows):
    errs.append("case-sec-loopback-latest-redirect must fail closed immediately without calling fallback API")

api_d = [r for r in http_rows if r["path"] == "/case-d/api/releases"]
if api_d:
    errs.append(f"Case D must make 0 API calls when latest succeeds, got {len(api_d)}")

api_dt = [r for r in http_rows if r["path"] == "/case-d-tamper/api/releases"]
if api_dt:
    errs.append(f"Case D-tamper must make 0 API calls when latest returns 200 with mismatched sha256, got {len(api_dt)}")

api_bad_url = [r for r in http_rows if r["path"].startswith("/case-a-bad-api-url/api/")]
if api_bad_url:
    errs.append(f"Case A-bad-api-url must reject userinfo URL before requesting API, got {api_bad_url}")

if errs:
    for e in errs:
        print(e)
    sys.exit(1)
print(f"verified {len(http_rows)} local HTTP requests: 0 external attempts, 0 token leaks, 0 unnecessary API calls")
PY
)"; then
  ok "$audit_msg"
else
  ko "请求审计失败：$(printf '%s' "$audit_msg" | tr '\n' ' ')"
fi

if [ "$FAIL" -eq 0 ]; then
  echo "== test-fetch-ffmpeg: green ✅ =="
else
  echo "== test-fetch-ffmpeg: RED ❌ =="
fi
exit "$FAIL"
