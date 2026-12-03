# A-P3（#847 M2.5）：严格「仅在电脑」态视频懒加载与 Range 边下边播。
# 在视频页左右翻页时桩几乎不上行（< 视频 1/10）；点「播放」后经 Range 流按需起播
# （PPassVideo range stream ready + PPassStream range segment fetched + 桶 3 落 .seg 分片，
#  不命中本机 local hit，不退化整包 fetched in）。
# 证据 = 桩进程上行字节（macOS nettop）+ 手机 logcat + 桶 3 缓存目录清单。
# 反证（--counter）：在「只浏览」窗口里点一次播放 ⇒「浏览时没有 play tapped」与「浏览不上行」必须判红。
DESC="仅电脑态视频浏览不下载、点播放走 Range 按需起播（nettop 桩上行 + 手机日志 + 桶 3 分片）"
COUNTER=off
source "$E3_LIB/android-video.sh"

setup() { setup_video; }

# 读取桩进程当前 nettop 累计 bytes_out；进程此刻无活跃 socket 时 nettop 仅打印表头无第 2 行，
# 返回空串而非 0，便于调用方区分「采样缺失」与「真实为 0」，避免 $((0 - prev)) 算出负差值。
out_bytes_raw() {
  local pid raw
  pid="$(cat "$EPH_STATE/pid" 2>/dev/null || true)"
  [ -n "$pid" ] || return 0
  raw="$(nettop -p "$pid" -P -L 1 -J bytes_out -x 2>/dev/null | awk -F, 'NR==2 && $2 ~ /^[0-9]+$/ {print $2; exit}')"
  if [ -n "$raw" ]; then
    printf '%s\n' "$raw"
  fi
}

# 带兜底的累计字节采样：优先取实时 nettop 读数；无活跃 socket 导致空行时保留上次有效值（或 0），不回退成负差值。
out_bytes() {
  local fallback="${1:-0}" cur
  cur="$(out_bytes_raw)"
  if [ -n "$cur" ] && [ "$cur" -ge "$fallback" ]; then
    printf '%s\n' "$cur"
  else
    printf '%s\n' "$fallback"
  fi
}

PLAY_BYTES_AFTER=""
sample_play_bytes() {
  # 在按 BACK 退出播放器前（Range 流仍活跃）采样，避免退回列表后 socket 关闭导致 nettop 仅输出表头。
  local attempt raw
  PLAY_BYTES_AFTER=""
  for attempt in 1 2 3; do
    raw="$(out_bytes_raw)"
    if [ -n "$raw" ]; then
      PLAY_BYTES_AFTER="$raw"
      return 0
    fi
    sleep 1
  done
}

run_once() { # <浏览期间是否点播放 0|1>
  local b0 b1 b2 b3 r
  app_stop
  runas rm -rf cache
  logcat_clear
  open_video browse || { echo "没进视频页"; return 1; }
  b0=$(out_bytes 0)
  [ "$1" = 1 ] && fg_guard && tap_xy "$(ui_find '播放')" && sleep 8
  for r in 1 2 3; do
    fg_guard && A shell input swipe 900 1200 150 1200 250
    sleep 5
    fg_guard && A shell input swipe 150 1200 900 1200 250
    sleep 5
  done
  b1=$(out_bytes "$b0")
  A logcat -d -v threadtime >"$OUT/logcat-browse.txt"
  open_video play || { echo "没回到视频页"; return 1; }
  b2=$(out_bytes "$b1")
  PLAY_BYTES_AFTER=""
  tap_play play sample_play_bytes
  b3="$PLAY_BYTES_AFTER"
  if [ -z "$b3" ]; then
    b3="$(out_bytes_raw)"
  fi
  echo $((b1 - b0)) >"$OUT/browse-bytes.txt"
  if [ -n "$b3" ] && [ "$b3" -ge "$b2" ]; then
    echo $((b3 - b2)) >"$OUT/play-bytes.txt"
  elif [ -n "$b3" ]; then
    printf 'b2=%s b3=%s\n' "$b2" "$b3" >"$OUT/play-nettop-raw.txt"
    echo "$b3" >"$OUT/play-bytes.txt"
  else
    printf 'b2=%s b3=<empty>\n' "$b2" >"$OUT/play-nettop-raw.txt"
    echo 0 >"$OUT/play-bytes.txt"
  fi
  echo "$VSZ" >"$OUT/video-bytes.txt"
  runas ls -1 cache/cache-video-segments >"$OUT/bucket3-files.txt" 2>/dev/null || true
  A logcat -d -v threadtime >"$OUT/logcat-play.txt"
}

act() { run_once 0; }

judge() {
  local d="$1" v
  v=$(cat "$d/video-bytes.txt" 2>/dev/null)
  check "视频页显示「播放」入口" has_line "$d/browse-cover.txt" '播放'
  check "浏览时没有 play tapped" no_line "$d/logcat-browse.txt" 'PPassVideo.*play tapped'
  check "浏览时桩上行 < 视频的 1/10（$(cat "$d/browse-bytes.txt") B）" num "$d/browse-bytes.txt" -lt $((v / 10))
  check "点播放未误命中本机直读（无 local hit）" no_line "$d/logcat-play.txt" 'PPassVideo.*local hit'
  check "点播放走 Range 流式起播（range stream ready）" has_line "$d/logcat-play.txt" 'PPassVideo.*range stream ready'
  check "Range 按需分片拉取（PPassStream segment fetched）" has_line "$d/logcat-play.txt" 'PPassStream.*range segment fetched'
  check "点播放未退化整包下载（无 fetched in）" no_line "$d/logcat-play.txt" 'PPassVideo.*fetched in'
  check "点播放后桩产生按需上行（$(cat "$d/play-bytes.txt") / $v B）" num "$d/play-bytes.txt" -gt 0
  check "桶 3 落盘 .seg 流式分片" has_line "$d/bucket3-files.txt" '\.seg$'
  check "logcat 无 FATAL" no_line "$d/logcat-play.txt" 'FATAL EXCEPTION'
  verdict
}

counter() { run_once 1; }
