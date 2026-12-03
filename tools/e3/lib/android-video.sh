# A-P3 / A-P5 共用：推一段今天日期的视频进相册、等它备份进桩，拿到它在桩索引里的 hash 与声明大小。
# shellcheck shell=bash
VNAME="PPR_E3V_vid.mp4"

# remove_local_video：把已备份进桩的测试视频从手机专用相册移除并刷新媒体库，
# 确保播放器进入严格「仅在电脑」态，避免 M1 LocalFirstLoader 命中本机 URI 绕过远端拉取。
remove_local_video() {
  A shell rm -f "$E3_ALBUM_DIR/$VNAME" >/dev/null 2>&1 || true
  A shell am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE \
    -d "file://$E3_ALBUM_DIR/$VNAME" >/dev/null 2>&1 || true
  A shell "content delete --uri content://media/external/video/media --where \"relative_path='Pictures/$E3_ALBUM/' AND _display_name='$VNAME'\"" >/dev/null 2>&1 || true
  sleep 2
}

# setup_video：配对 + 推视频 + 等入库 + 清理手机本地副本（严格仅电脑态）；设 VH（hash 小写十六进制）、VSZ（索引里的 bytes）
setup_video() {
  local i
  ensure_paired "$EV" || { echo "配对没走完"; return 1; }
  VH=$(eph_sql "select lower(hex(hash)) from asset where rel_path like '%$VNAME'")
  if [ -z "$VH" ]; then
    mkdir -p "$E3_STATE/video"
    ffmpeg -loglevel error -y -f lavfi -i testsrc2=size=1280x720:rate=30 -t 16 -c:v libx264 -b:v 8M \
      -pix_fmt yuv420p -movflags +faststart "$E3_STATE/video/$VNAME" || return 1
    push_photos "$E3_STATE/video"
    for i in $(seq 1 60); do
      sleep 4
      VH=$(eph_sql "select lower(hex(hash)) from asset where rel_path like '%$VNAME'")
      [ -n "$VH" ] && break
    done
  fi
  [ -n "$VH" ] || { echo "视频没进桩"; return 1; }
  VSZ=$(eph_sql "select bytes from asset where lower(hex(hash))='$VH'")
  remove_local_video
  echo "视频 hash=${VH:0:16} bytes=${VSZ}（手机本地副本已清除，仅在电脑态）"
}

# open_video <证据前缀>：重开 App → 网格里点这段视频 → 进视频页；成功返回 0
open_video() {
  local xy
  reopen
  wait_text "${VH:0:8}" 30 || true
  xy=$(ui_find "${VH:0:8}") || xy=$(first_cell_xy) || return 1
  fg_guard && tap_xy "$xy"
  wait_text "播放" 15 || return 1
  ui_dump "$OUT/$1-cover.xml"
  ui_texts "$OUT/$1-cover.xml" >"$OUT/$1-cover.txt"
  shot "$OUT/$1-cover.png"
}
# tap_play <证据前缀> [退回前回调]：点「播放」，等手机出结论日志（兼容 Range 流式起播与错误/下载回退），采集；
# 若传入退回前回调（如 p3-video-lazy 在流仍活跃时采样 nettop），在按 BACK 退出播放器前执行。
tap_play() {
  local i prefix="$1" before_back="${2:-}"
  fg_guard && tap_xy "$(ui_find '播放')"
  for i in $(seq 1 40); do
    sleep 1
    A logcat -d | grep -q 'PPassVideo.*\(range stream ready\|stream open failed\|stream rejected\|fetched in\|fetch failed\|fetch stopped\|not fetched\|more data than declared\|grew past\)' && break
  done
  sleep 3
  ui_dump "$OUT/${prefix}-after.xml"
  ui_texts "$OUT/${prefix}-after.xml" >"$OUT/${prefix}-after.txt"
  shot "$OUT/${prefix}-after.png"
  if [ -n "$before_back" ]; then
    "$before_back"
  fi
  fg_guard && A shell input keyevent BACK
  sleep 1
}
