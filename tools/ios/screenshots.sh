#!/usr/bin/env bash
# iOS 逐屏截图（#315）：构建一次，按「场景 × 路由」逐个冷启动 App 截图。演示数据，不点坐标。
#
#   tools/ios/screenshots.sh [输出目录]      # 默认 apps/ios/build/screenshots（不入库）
#   IOS_SHOT_LANG=en|zh-Hans|de|ja tools/ios/screenshots.sh # 界面语言（默认 zh-Hans）
#
# 场景（PPASS_SCENARIO）与路由（PPASS_ROUTE）的取值见 FakeBackend.swift / RootView.swift。
# #943：外观与字号可选——IOS_SHOT_APPEARANCE=light|dark（默认 light）、
#   IOS_SHOT_SIZE=默认 large，可取 extra-extra-extra-large / accessibility-extra-extra-extra-large 等
#   （xcrun simctl ui <udid> content_size 的取值）。要全矩阵：tools/ios/screenshots.sh 跑四次，输出分目录。
# 商店截图：IOS_SHOT_PHOTOS=<装 JPG 的目录> 让演示数据改用真实照片（见 FakeTimeline.swift 的 FakeImages），
#   IOS_SIM_NAME="iPhone 17 Pro Max" 出 6.9 英寸的商店尺寸（1320×2868）。
#   IOS_SHOT_NETWORK=5g 状态栏显示蜂窝 5G（默认 Wi-Fi）；IOS_SHOT_ONLY="07-viewer-video ..." 只截列出的几张。
#   IOS_SHOT_VIEWER_ITEM=<序号> 看图页打开第几条（从 0 数，默认第一张照片）。
#   IOS_SHOT_FLIP_MINE=1 演示数据里「本机 / 家人」对调（同一张照片截成「来自你的手机」）。状态栏一律满电、不显示充电。照片在 P-Pass-promo/assets/store-photos/。
# 本脚本启动的模拟器结束时关掉。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
IOS="$ROOT/apps/ios"
OUT="${1:-$IOS/build/screenshots}"
LANG_CODE="${IOS_SHOT_LANG:-zh-Hans}"
DERIVED="$IOS/build/DerivedData"
BUNDLE_ID=com.hawkeyexb.ppass

(cd "$IOS" && xcodegen generate --quiet)
UDID=$("$ROOT/tools/ios/sim.sh" udid)
STATE=$(xcrun simctl list devices -j | jq -r --arg u "$UDID" '.devices[][] | select(.udid == $u) | .state')
if [ "$STATE" != "Booted" ]; then
  trap 'xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true' EXIT
  xcrun simctl boot "$UDID"
fi
xcrun simctl bootstatus "$UDID" -b >/dev/null

xcodebuild build -project "$IOS/PPass.xcodeproj" -scheme PPass -destination "id=${UDID}" \
  -derivedDataPath "$DERIVED" -quiet
APP="$DERIVED/Build/Products/Debug-iphonesimulator/PPass.app"
xcrun simctl install "$UDID" "$APP"
xcrun simctl status_bar "$UDID" clear || true
if [ "${IOS_SHOT_NETWORK:-wifi}" = 5g ]; then
  # 「在外用 5G」那张商店图：状态栏显示蜂窝 5G。只能给 --dataNetwork，再加任何 --wifi* 参数
  # 状态栏就会改画灰色 Wi-Fi 图标、不显示「5G」（iOS 26.4 模拟器实测）。
  xcrun simctl status_bar "$UDID" override --time 9:41 --batteryState discharging --batteryLevel 100 \
    --dataNetwork 5g --cellularBars 4 || true
else
  # 正常状态：Wi-Fi 满格 + 蜂窝 4 格（不给蜂窝参数时状态栏是「无 SIM」的四个点）。
  xcrun simctl status_bar "$UDID" override --time 9:41 --batteryState discharging --batteryLevel 100 \
    --dataNetwork wifi --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4 --operatorName '' || true
fi
xcrun simctl ui "$UDID" appearance "${IOS_SHOT_APPEARANCE:-light}"
xcrun simctl ui "$UDID" content_size "${IOS_SHOT_SIZE:-large}"
mkdir -p "$OUT"

shot() { # <文件名> <场景> <路由> [等待秒数]
  local name="$1" scenario="$2" route="$3" wait="${4:-3}"
  if [ -n "${IOS_SHOT_ONLY:-}" ] && [[ " $IOS_SHOT_ONLY " != *" $name "* ]]; then return 0; fi
  local apple_locale
  case "$LANG_CODE" in
    zh-Hans) apple_locale="zh_Hans_CN" ;;
    en) apple_locale="en_US" ;;
    de) apple_locale="de_DE" ;;
    ja) apple_locale="ja_JP" ;;
    *) apple_locale="${LANG_CODE/-/_}" ;;
  esac
  SIMCTL_CHILD_PPASS_SCENARIO="$scenario" SIMCTL_CHILD_PPASS_ROUTE="$route" \
    SIMCTL_CHILD_PPASS_DEMO_PHOTOS="${IOS_SHOT_PHOTOS:-}" \
    SIMCTL_CHILD_PPASS_VIEWER_ITEM="${IOS_SHOT_VIEWER_ITEM:-}" \
    SIMCTL_CHILD_PPASS_DEMO_FLIP_MINE="${IOS_SHOT_FLIP_MINE:-}" \
    xcrun simctl launch --terminate-running-process "$UDID" "$BUNDLE_ID" \
    -AppleLanguages "($LANG_CODE)" -AppleLocale "$apple_locale" >/dev/null
  sleep "$wait"
  xcrun simctl io "$UDID" screenshot --type=png "$OUT/${name}.png" >/dev/null 2>&1
  echo "  ${name}.png  (scenario=${scenario} route=${route})"
}

echo "截图 → ${OUT}（语言 ${LANG_CODE}）"
# 两个 tab 与时间线
shot 01-photos-grid normal photos
shot 08-photos-family normal family
shot 02-photos-loading timelineLoading photos 2
shot 03-photos-empty timelineEmpty photos
shot 04-photos-error timelineError photos
shot 05-photos-lost lost photos
shot 06-viewer-photo normal viewer 4
shot 07-viewer-video normal video 6
# 设置 tab（首页）的各个状态
shot 10-home-idle-pending normal settings
shot 11-home-sending sending settings
shot 12-home-paused paused settings
shot 13-home-waiting waiting settings
shot 14-home-all-safe allSafe settings
shot 15-home-trouble trouble settings
shot 16-home-partial-access partialAccess settings
shot 17-home-no-access noAccess settings
shot 18-home-no-albums noAlbums settings
shot 19-home-pairing-lost lost settings
shot 25-settings-background-off backgroundOff settings
# 子页
shot 20-albums normal bucket
shot 23-albums-partial-access partialAccess bucket
shot 24-albums-no-access noAccess bucket
shot 21-storage normal storage
shot 22-diagnostics normal diagnostics
shot 26-safe-cleanup normal cleanup
shot 27-buyout-summary normal buyout
# 配对
shot 30-welcome notPaired welcome
shot 31-scan-no-camera notPaired scan
shot 32-manual notPaired manual
shot 33-pair-waiting notPaired pairWaiting
shot 38-pair-code notPaired pairCode
shot 34-pair-refused notPaired pairRefused
shot 35-pair-lapsed notPaired pairLapsed
shot 36-pair-failed notPaired pairFailed
shot 37-backup-started normal backupStarted
xcrun simctl ui "$UDID" appearance light
xcrun simctl ui "$UDID" content_size large
xcrun simctl status_bar "$UDID" clear || true
echo "完成：$(ls "$OUT" | wc -l | tr -d ' ') 张"
