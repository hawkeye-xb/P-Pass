#!/usr/bin/env bash
# Architecture enforcement script for P-Pass
# Rules:
#   B.1 — `iroh` only in crates/transport/
#   B.2 — platform cfg only in crates/platform/, subject to the exemptions
#         documented in the B.2 block below. Covers #[cfg(...)],
#         #[cfg_attr(...)], and cfg!(...) forms, on every platform axis:
#         unix, windows, linux, macos, target_os, target_family, target_env.
#         Err on the side of false positives; the platform crate is exempt.
#   B.3 — 设备档案与审计永不删除，配对记录可以物理删除（DEV-02，#1117 改写）：
#         crates/ 内不允许 `DELETE FROM device_profile` 或任何审计表；
#         对 pairing 表的任何写入（INSERT / REPLACE / UPDATE / DELETE）只许出现在
#         crates/storage/src/device_repo.rs（三个写方法：accept_pairing /
#         remove_pairing / remove_all_pairings，写后同步内存副本）。跨行、引号、
#         schema 前缀写法同样拦（#1040）。
#   B.4 — 审计与照片来源只挂设备 NodeId（档案），不挂配对记录 id（#1117）：
#         建 / 改审计表与 asset 表的 SQL 不得引用 pairing，audit_repo.rs /
#         asset_repo.rs 不得出现 pairing_id——配对记录一删，挂在它上面的就悬空。
#   B.5 — 授权点只读配对记录的内存副本（#1117）：daemon 的 authz.rs / router.rs /
#         blobs_gate.rs / download.rs 不得查库取设备或配对（get_device /
#         list_devices / list_pairings / SQL 里的 pairing 表）。
#   G1  — 桌面壳（apps/desktop）不判断平台、不读 HOME/USERPROFILE/LANG、
#         不拼 plist 路径。平台信息只许经 adapter 或 daemon 返回的字段（#1040）。
#   G5  — 平台实现只在 crates/platform（#1040，细则见下方 G1/G5 段）。
#   G4  — 桌面壳（apps/desktop）不写 config.toml、不渲染 config 模板（#1045，
#         S-5：config 的唯一写者是 daemon 的 `config` 子命令）。无白名单，零容忍。
#   G2  — 核心（crates/**，除 crates/platform）里没有托管代码：不调托管端口的
#         方法、不用托管类型、不碰 launchd/计划任务机制（#1046，S3/S-11）。
#         无白名单，零容忍。
#   G3  — 核心 crate 只依赖「平台能力」trait（PlatformAdapter），不许引用
#         「托管」trait（HostingAdapter / platform::hosting）（#1043，S-9）。
#   M.1 — iOS UI 目录（apps/ios/PPass/{App,Home,Photos,Pairing,Diagnostics,Design}/**）
#         不得导入 Photos 或调用 PHPhotoLibrary/PHAsset，必须走统一媒体抽象层
#         （Live/ / PPassMedia，#1990-1）。无白名单，零容忍。
#   M.2 — Android UI 目录（apps/android/**/ui/**）不得导入或使用
#         android.provider.MediaStore 与 android.content.ContentResolver，必须走
#         统一媒体/备份层（com.hawkeyexb.ppass.backup.*，#1990-1）。无白名单，零容忍。
#   M.3 — 界面只读派生后的连接状态（#2007）：UI 不得直读半成品传输/连接字段
#         （pairingLost / liveState / timeline.state），点号访问允许跨行缩进。
#   M.4 — 移动端业务视图不得写裸字号（#1990-4）：Android 走
#         MaterialTheme.typography，iOS 走 PPFont；主题/token 定义文件豁免。
#   M.5 — 移动端次级页不得手搓返回顶栏（#1990-4）：用了返回图标就必须用平台
#         原生顶栏（Android TopAppBar / iOS .toolbar）；全屏媒体预览浮层豁免。
#   T.1 — 测试代码禁新增 0.0.0.0 / Ipv4Addr::UNSPECIFIED 等通配地址监听
#         （#2445 INV-2，防 macOS 防火墙连环弹窗）；存量登记在 arch-allowlist.txt。
#   T.2 — 测试代码禁新增纯 bounds.height > 0 / frame.height > 0 等空壳 UI 断言
#         （#2445 INV-3）；存量登记在 arch-allowlist.txt。
#   T.3 — iOS Swift 测试禁无锁 CheckedContinuation 或混用 Task.yield()
#         （#2445 INV-3）；零存量，零容忍。
#   T.4 — 测试代码禁新增固定 sleep 门闩（#2445 INV-3）；存量登记在 arch-allowlist.txt。
#   G1/G5/T.1/T.2/T.4 是「存量不增」的锁：现有越界登记在 tools/arch-allowlist.txt，
#   登记数必须与命中数精确相等，且登记相对基线分支只许降、不许升。
#   迁移卡做完后该文件清零。自测：tools/test-arch-check.sh。
#
# 环境变量（给自测与「只报告」模式用，CI 不设置）：
#   ARCH_ROOT           被检查的仓库根（默认脚本所在仓库）
#   ARCH_ALLOWLIST      白名单路径（默认 $ARCH_ROOT/tools/arch-allowlist.txt）
#   ARCH_REPORT_ONLY=1  G1/G5/T.1/T.2/T.4 只打印全部命中，不比对白名单、不判红
#   ARCH_BASE_REF       白名单「只降不升」的基线 git ref（默认 origin/main）
#   ARCH_RATCHET_SKIP=1 显式跳过基线比对（push 到 main：PR 阶段已比过）
#   ARCH_G3_MODE        G3 的模式：report（只列命中）/ enforce（命中即红）；
#                       不设时取下方 G3_DEFAULT_MODE
set -euo pipefail

RATCHET_RULES="G1 G5 T.1 T.2 T.4"

FAIL=0
ROOT="${ARCH_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
ALLOWLIST="${ARCH_ALLOWLIST:-$ROOT/tools/arch-allowlist.txt}"
REPORT_ONLY="${ARCH_REPORT_ONLY:-0}"

TMP_FILES=()
new_tmp() {
  local t
  t="$(mktemp)"
  TMP_FILES+=("$t")
  printf '%s\n' "$t"
}
cleanup_tmp() {
  local t
  for t in ${TMP_FILES[@]+"${TMP_FILES[@]}"}; do rm -f "$t"; done
}
trap cleanup_tmp EXIT

# ── B.1: iroh isolation ─────────────────────────────

echo "==> B.1: iroh import isolation (transport only)"

# Find Rust files outside crates/transport/ that reference 'iroh' as a crate import
# (exclude comments and string literals — just look for `use iroh` or `iroh::` or `extern crate iroh`)
VIOLATIONS_B1=$(grep -rn --include='*.rs' \
  -E '(^use iroh|iroh::|extern crate iroh)' \
  "$ROOT/crates" \
  | grep -v 'crates/transport/' \
  || true)

if [ -n "$VIOLATIONS_B1" ]; then
  echo "❌ B.1 VIOLATION: iroh imports found outside crates/transport/:"
  echo "$VIOLATIONS_B1"
  FAIL=1
else
  echo "   ✅ B.1: clean"
fi

# Also check Cargo.toml dependencies for iroh outside transport
VIOLATIONS_B1_TOML=$(grep -rn --include='Cargo.toml' \
  -E '^iroh' \
  "$ROOT/crates" \
  | grep -v 'crates/transport/' \
  || true)

if [ -n "$VIOLATIONS_B1_TOML" ]; then
  echo "❌ B.1 VIOLATION: iroh dependency in Cargo.toml outside crates/transport/:"
  echo "$VIOLATIONS_B1_TOML"
  FAIL=1
else
  echo "   ✅ B.1 (Cargo.toml): clean"
fi

# ── B.2: platform cfg isolation ─────────────────────

echo "==> B.2: platform #[cfg] / cfg_attr / cfg!() isolation (platform crate only)"

# What counts as a platform cfg (QA-09 #186 ruling): any cfg WE wrote that
# forks behavior per operating system — #[cfg(unix)], #[cfg(not(unix))],
# #[cfg(windows)], #[cfg(target_os = "...")], cfg!(...), and the same
# predicates inside #[cfg_attr(...)]. Framework-provided cross-platform APIs
# never surface here, so they are out of scope by construction.
#
# Scan scope (QA-09 #186 acceptance 4):
#   crates/** — always scanned.
#   apps/**   — scanned. apps/android has no Rust today; the desktop shell's
#               EXISTING forks are grandfathered per-file below (#211).
#   tools/**  — NOT scanned: dev tooling, not the product architecture
#               surface (verified: zero platform-cfg hits in tools/ at
#               main 63fb79e).
#
# Exemptions, in application order:
#   1. crates/platform/ — the rule's home.
#   2. windows_subsystem BY ATTRIBUTE NAME — the linker directive
#      #![cfg_attr(..., windows_subsystem = "windows")] is required by the
#      language at the bin crate root and forks no code path. Only the
#      attribute name is exempt: a cfg_attr carrying any OTHER attribute on
#      a platform predicate still flags. Not file-based, not crate-based.
#   3.（原「存量分叉按文件豁免」——**2026-09-21 全部销号，豁免清单为空**。）
#
#      daemon 侧 7 处 → PR #280；桌面壳 18 处 → #211 桌面壳批次。
#
#      中间挡路的 3 处「只挂在测试上的平台门」**没有开豁免**：建「指向目录
#      的链接」那个能力搬进了 crates/platform 的 test-support feature
#      （#287 / PR #329）。那张卡问的就是「能做到为什么要豁免」，答案是不
#      豁免——要往回加豁免之前，请先读一遍它。
#
#      现在 crates/** 与 apps/** 里**任何**平台分叉都必须走
#      crates/platform/，没有例外文件。加例外需要 issue 拍板。
VIOLATIONS_B2=$(grep -rn --include='*.rs' \
  -E '\bcfg(_attr)?\b.*\b(unix|windows|linux|macos|target_os|target_family|target_env)\b' \
  "$ROOT/crates" "$ROOT/apps" \
  | grep -v 'crates/platform/' \
  | grep -v 'windows_subsystem' \
  || true)

if [ -n "$VIOLATIONS_B2" ]; then
  echo "❌ B.2 VIOLATION: platform cfg found outside crates/platform/:"
  echo "$VIOLATIONS_B2"
  FAIL=1
else
  echo "   ✅ B.2: clean"
fi

# ── 多行扫描器（B.3 / G1 / G5 共用）────────────────────
#
# 为什么不用 grep：grep 逐行匹配，`DELETE\n  FROM device` 这种跨行写法看不到。
# perl -0777 把整个文件当一个字符串，正则里 \s 能跨过换行；行号用匹配起点之前
# 的换行数还原。macOS 与 ubuntu 都自带 perl。
#
# 用法：scan_files <perl 正则> <strip 0|1|2> <flags> < NUL 分隔的文件清单
#   strip=1 去掉注释；strip=2 在 1 之外再丢掉文件尾部的 `#[cfg(test)] mod … {` 测试模块
#   （Rust 约定测试模块放文件末尾；测试夹具里造 config 文件不是产品代码）。只认
#   「cfg(test) 紧跟 mod」的写法——挂在 use / fn 上的 `#[cfg(test)]` 不会藏住后面的代码。
# 输出：<相对 ROOT 的路径>\t<行号>（同一行只记一次）
scan_files() {
  local re="$1" strip="$2" flags="$3" all="${4:-0}"
  # xargs -r 不是 POSIX（BSD xargs 空输入也会跑一次 perl），所以先判空。
  local list
  list=$(mktemp)
  cat >"$list"
  if [ -s "$list" ]; then
    xargs -0 perl -0777 -e '
      my ($re, $strip, $flags, $root, $all) = splice(@ARGV, 0, 5);
      my $qr = $flags =~ /i/ ? qr/$re/im : qr/$re/m;
      for my $f (@ARGV) {
        open(my $fh, "<", $f) or next;
        local $/; my $t = <$fh>; close $fh;
        # 注释行换成空串但保留换行（行号不漂）；注释里讲 HOME/plist 不算越界。
        $t =~ s{^[ \t]*(?://|/\*|\*(?:\s|\z)|<!--|\#(?![\[!]))[^\n]*}{}mg if $strip;
        # 与 B.2 同一条豁免：windows_subsystem 是语言要求写在 bin 根上的链接器
        # 指令，不分叉任何代码路径。
        $t =~ s{windows_subsystem\s*=\s*"windows"}{}g if $strip;
        $t =~ s{^\#\[cfg\(test\)\]\s*mod\s+\w+\s*\{.*}{}ms if $strip == 2;
        my %seen;
        while ($t =~ /$qr/g) {
          my $ln = (substr($t, 0, $-[0]) =~ tr/\n//) + 1;
          next if !$all && $seen{$ln}++;
          (my $rel = $f) =~ s{^\Q$root\E/}{};
          print "$rel\t$ln\n";
        }
      }
    ' "$re" "$strip" "$flags" "$ROOT" "$all" <"$list"
  fi
  rm -f "$list"
}

# 文件清单（NUL 分隔）：list_files <目录...> -- <find 名字过滤...>
# 统一排除构建产物目录；不存在的目录直接跳过。
list_files() {
  local dirs=() expr=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    [ -d "$1" ] && dirs+=("$1")
    shift
  done
  shift || true
  local n
  for n in "$@"; do
    [ ${#expr[@]} -gt 0 ] && expr+=(-o)
    expr+=(-name "$n")
  done
  [ ${#dirs[@]} -eq 0 ] && return 0
  find "${dirs[@]}" \( -name target -o -name node_modules -o -name dist -o -name .svelte-kit -o -name build -o -name .gradle -o -name .build -o -name DerivedData -o -name Pods \) -prune -o \
    -type f \( "${expr[@]}" \) -print0
}

TEST_PATH_PERL='m{(?:^|/)(?:tests|test|androidTest|__tests__|[^/]*Tests|[^/]*UITests)/} || m{(?:_test\.rs|(?:Test|Tests)\.(?:kt|java|swift)|\.(?:test|spec)\.(?:js|mjs|ts))$}'

# 缓存独立测试文件清单与非测试 .rs 清单，避免 T.1..T.4 重复 find + perl（大幅加速 test-arch-check.sh）。
CACHE_TEST_FILES=""
CACHE_NON_TEST_RS=""
ensure_test_file_caches() {
  [ -n "$CACHE_TEST_FILES" ] && return 0
  CACHE_TEST_FILES="$(new_tmp)"
  CACHE_NON_TEST_RS="$(new_tmp)"
  list_files "$ROOT/crates" "$ROOT/apps" -- '*.rs' '*.kt' '*.java' '*.swift' '*.js' '*.mjs' '*.ts' \
    | ROOT_ARG="$ROOT" TEST_PERL="$TEST_PATH_PERL" TF_OUT="$CACHE_TEST_FILES" RS_OUT="$CACHE_NON_TEST_RS" perl -0e '
        my $root = $ENV{ROOT_ARG};
        my $test_re = qr{(?:^|/)(?:tests|test|androidTest|__tests__|[^/]*Tests|[^/]*UITests)/|(?:_test\.rs|(?:Test|Tests)\.(?:kt|java|swift)|\.(?:test|spec)\.(?:js|mjs|ts))$};
        open(my $tf, ">", $ENV{TF_OUT}) or die $!;
        open(my $rf, ">", $ENV{RS_OUT}) or die $!;
        local $/ = "\0";
        while (my $f = <STDIN>) {
          chomp $f;
          next unless length $f;
          (my $rel = $f) =~ s{^\Q$root\E/}{};
          if ($rel =~ $test_re) {
            print $tf "$f\0";
          } elsif ($rel =~ /\.rs$/) {
            print $rf "$f\0";
          }
        }
        close $tf; close $rf;
      '
}

# scan_test_code <perl_re> <include_cfg_test:0|1> <ext_filter_re> <rule_tag>
# 剥离块注释与行注释（保留换行符），按行去重输出 `<rule_tag>\t<rel>\t<ln>`。
scan_test_code() {
  local re="$1" inc_cfg="$2" ext_re="$3" rule_tag="$4"
  ensure_test_file_caches
  if [ -s "$CACHE_TEST_FILES" ]; then
    local list
    list="$(new_tmp)"
    EXT_RE="$ext_re" perl -0ne '
      my $f = $_; chomp $f;
      print "$f\0" if $f =~ /\.(?:$ENV{EXT_RE})\z/;
    ' <"$CACHE_TEST_FILES" >"$list"
    if [ -s "$list" ]; then
      xargs -0 perl -0777 -e '
        my ($re, $root, $tag) = splice(@ARGV, 0, 3);
        my $qr = qr/$re/m;
        for my $f (@ARGV) {
          open(my $fh, "<", $f) or next;
          local $/; my $t = <$fh>; close $fh;
          $t =~ s{/\*.*?\*/}{ my $s = $&; $s =~ s/[^\n]/ /g; $s }gse;
          $t =~ s{^[ \t]*(?://|/\*|\*(?:\s|\z))[^\n]*}{}mg;
          my %seen;
          while ($t =~ /$qr/g) {
            my $ln = (substr($t, 0, $-[0]) =~ tr/\n//) + 1;
            next if $seen{$ln}++;
            (my $rel = $f) =~ s{^\Q$root\E/}{};
            print "$tag\t$rel\t$ln\n";
          }
        }
      ' "$re" "$ROOT" "$rule_tag" <"$list"
    fi
  fi
  if [ "$inc_cfg" = "1" ] && [ -s "$CACHE_NON_TEST_RS" ]; then
    xargs -0 perl -0777 -e '
      my ($re, $root, $tag) = splice(@ARGV, 0, 3);
      my $qr = qr/$re/m;
      for my $f (@ARGV) {
        open(my $fh, "<", $f) or next;
        local $/; my $orig = <$fh>; close $fh;
        next unless $orig =~ m{^[ \t]*\#\[cfg\(test\)\](?:\s*\#\[[^\]]*\])*\s*(?:pub(?:\([^)]*\))?\s+)?mod\s+\w+\s*\{}m;
        my $start = $-[0];
        my $off = (substr($orig, 0, $start) =~ tr/\n//);
        my $t = substr($orig, $start);
        $t =~ s{/\*.*?\*/}{ my $s = $&; $s =~ s/[^\n]/ /g; $s }gse;
        $t =~ s{^[ \t]*(?://|/\*|\*(?:\s|\z))[^\n]*}{}mg;
        my %seen;
        while ($t =~ /$qr/g) {
          my $ln = $off + (substr($t, 0, $-[0]) =~ tr/\n//) + 1;
          next if $seen{$ln}++;
          (my $rel = $f) =~ s{^\Q$root\E/}{};
          print "$tag\t$rel\t$ln\n";
        }
      }
    ' "$re" "$ROOT" "$rule_tag" <"$CACHE_NON_TEST_RS"
  fi
}

# ── B.2 扩展：硬编码平台路径（#402）────────────────────
#
# B.2 的 grep 只认 cfg + 平台词，认不出「硬编码平台路径」这种同样是平台分叉的
# 写法——crates/media-codec/src/quicklook.rs 里的 /usr/bin/qlmanage 就是 macOS
# 专属路径，功能上就是平台分叉，但那条 grep 看不见它。这里补一条：crates/** 与
# apps/** 的 Rust 里，硬编码的 Unix 绝对路径 / Windows 路径命中即红，除非命中行
# 或其上方 8 行内的 `//` 注释里有放行标记（见 PLATFORM_PATH_MARKER）。合法的只有
# 「探测式」写法（Path::new(...).is_file()/.exists()，不在就 None），但门禁不猜
# 语义、只看标记。标记只认注释里的声明、不认代码字符串；legacy 标记收窄到
# quicklook.rs 文件头那种「(arch rule B.2, …)」声明句式，普通叙述里恰好出现的
# `arch rule B.2`（如 ffmpeg.rs 模块头解释规则）不算（#1679）。
#
# 豁免：crates/platform/（平台 crate 本家）、tests/（测试夹具）、注释行、
# 文件尾部的 #[cfg(test)] mod（与 G4 同口径）。
#
# 变异反证见 tools/test-arch-check.sh：ARCH_PLATFORM_PATH_RE 可覆盖正则，测试把
# 它换成不匹配任何东西的正则，正样例必须漏报——证明「未声明路径必须红」不是恒真式。
PLATFORM_PATH_RE='"(?:/(?:usr|etc|bin|sbin|opt|Library|System|Applications|Volumes|Users|home|proc|dev|private)/|[A-Za-z]:[\\/]|[\\]{2,}[A-Za-z0-9$-][A-Za-z0-9._$-]*[\\])|%(?:APPDATA|LOCALAPPDATA|PROGRAMFILES)%|System32|Program[[:space:]]+Files|[\\]+\?[\\]+(?:[A-Za-z]:|UNC[\\])|HKEY_(?:CURRENT_USER|LOCAL_MACHINE|CLASSES_ROOT|USERS|CURRENT_CONFIG)[\\]'
[ -n "${ARCH_PLATFORM_PATH_RE:-}" ] && PLATFORM_PATH_RE="$ARCH_PLATFORM_PATH_RE"
# legacy 标记只认声明句式 `(arch rule B.2, …)`：B.2 后必须紧跟逗号，普通引用
# `// See (arch rule B.2) for details.` 不能当放行标记（#1679 评审）。
PLATFORM_PATH_MARKER='//[^\n]*(?:arch-allow:[[:space:]]*platform-path|\(arch[[:space:]]+rule[[:space:]]+B\.2,)'

VIOLATIONS_B2_PATHS=$(
  list_files "$ROOT/crates" "$ROOT/apps" -- '*.rs' \
    | tr '\0' '\n' | { grep -v '/crates/platform/' || true; } | { grep -v '/tests/' || true; } | tr '\n' '\0' \
    | xargs -0 perl -0777 -e '
        my ($re, $marker, $root) = splice(@ARGV, 0, 3);
        my $qr = qr/$re/m; my $mq = qr/$marker/;
        for my $f (@ARGV) {
          open(my $fh, "<", $f) or next;
          local $/; my $orig = <$fh>; close $fh;
          my $t = $orig;
          $t =~ s{^[ \t]*(?://|/\*|\*(?:\s|\z)|\#(?![\[!]))[^\n]*}{}mg;
          $t =~ s{^\#\[cfg\(test\)\]\s*mod\s+\w+\s*\{.*}{}ms;
          my @ol = split /\n/, $orig, -1;
          my %seen;
          while ($t =~ /$qr/g) {
            my $ln = (substr($t, 0, $-[0]) =~ tr/\n//) + 1;
            next if $seen{$ln}++;
            my $ok = 0;
            my $lo = $ln - 9; $lo = 0 if $lo < 0;
            for my $i ($lo .. $ln - 1) {
              if (($ol[$i] // "") =~ /$mq/) { $ok = 1; last; }
            }
            next if $ok;
            (my $rel = $f) =~ s{^\Q$root\E/}{};
            print "$rel\t$ln\n";
          }
        }
      ' "$PLATFORM_PATH_RE" "$PLATFORM_PATH_MARKER" "$ROOT"
)

if [ -n "$VIOLATIONS_B2_PATHS" ]; then
  echo "❌ B.2 VIOLATION: hardcoded platform path without arch-allow marker:"
  printf '%s\n' "$VIOLATIONS_B2_PATHS" | awk -F'\t' '{print "     " $1 " 行 " $2}'
  FAIL=1
else
  echo "   ✅ B.2 platform-path: clean"
fi

# ── B.3: device profiles and audit are never deleted ─────────

echo "==> B.3: device profiles / audit never deleted; pairing records only via device_repo.rs (DEV-02, #1117)"

# DEV-02 (验收人 2026-09-17/09-18 拍板)：「本地不应该把这个设备的记录删除
# 掉」，以及「任何设备都不应该对其它设备的记录有影响，尤其是删除」。
#
# #1117 把「它是谁」和「它现在凭什么能连」拆成两张表（对齐 HomeKit / 蓝牙 /
# Matter 的 pairing list）：设备档案 `device_profile` 与审计表永不删除；配对
# 记录 `pairing` 断开 / 撤销 / 换身份时物理删除，且只许经 storage 里那一处
# 实现删除（daemon 的唯一入口 `crate::unpair` 调它），挂在它上面的水位与租约
# 由外键级联删除。
#
# 为什么是门禁而不是测试：语义靠人记会再漏——同形状的前例是
# `flowTriggerLock`（MOB-88 #204：7 个入口记住 5 个）。行为测试证明
# 「这次没删」，门禁证明「以后删不进来」。
#
# #1040：整文件多行匹配——关键字之间允许任意空白/换行/Rust 字符串的行尾反斜杠
# 续行，表名允许引号（"" `` []、Rust 字符串里的 \"）与 schema 前缀。表名后
# 不得再接字符（`device_profile_x` 这类不误报）。
# 自测：tools/test-arch-check.sh（含「还原成逐行 grep 则三个样例全漏」的反证）。
b3_re() { # <表名正则> → 多行 DELETE 正则
  printf '%s' 'DELETE(?:\s|\\)+FROM(?:\s|\\)+(?:(?:\\?["`\[])?\w+(?:\\?["`\]])?\s*\.\s*)?(?:\\?["`\[])?(?:'"$1"')(?:\\?["`\]])?(?!\w)'
}
B3_RE="$(b3_re 'device_profile|audit_event|audit_operation|audit_item_evidence|audit_tombstone|audit_decision')"
# 对 pairing 表的任何写入：DELETE FROM / INSERT [OR …] INTO / REPLACE INTO / UPDATE [OR …]。
B3_PAIRING_RE='(?:DELETE(?:\s|\\)+FROM|INSERT(?:(?:\s|\\)+OR(?:\s|\\)+\w+)?(?:\s|\\)+INTO|REPLACE(?:\s|\\)+INTO|UPDATE(?:(?:\s|\\)+OR(?:\s|\\)+\w+)?)(?:\s|\\)+(?:(?:\\?["`\[])?\w+(?:\\?["`\]])?\s*\.\s*)?(?:\\?["`\[])?pairing(?:\\?["`\]])?(?!\w)'
B3_PAIRING_HOME="crates/storage/src/device_repo.rs"
VIOLATIONS_B3=$(list_files "$ROOT/crates" -- '*.rs' '*.sql' | scan_files "$B3_RE" 0 i | sort || true)
VIOLATIONS_B3_PAIRING=$(list_files "$ROOT/crates" -- '*.rs' '*.sql' | scan_files "$B3_PAIRING_RE" 0 i \
  | awk -F'\t' -v home="$B3_PAIRING_HOME" '$1 != home' | sort || true)

if [ -n "$VIOLATIONS_B3" ]; then
  echo "❌ B.3 VIOLATION: 设备档案与审计永不删除:"
  echo "$VIOLATIONS_B3" | awk -F'\t' '{print "   " $1 ":" $2}'
  FAIL=1
fi
if [ -n "$VIOLATIONS_B3_PAIRING" ]; then
  echo "❌ B.3 VIOLATION: 配对记录只许在 $B3_PAIRING_HOME 里写入或删除（三个写方法；daemon 删配对经 crate::unpair 唯一入口）:"
  echo "$VIOLATIONS_B3_PAIRING" | awk -F'\t' '{print "   " $1 ":" $2}'
  FAIL=1
fi
if [ -z "$VIOLATIONS_B3" ] && [ -z "$VIOLATIONS_B3_PAIRING" ]; then
  echo "   ✅ B.3: clean"
fi

# ── B.4: audit and photo provenance hang on the NodeId, never on a pairing ──

echo "==> B.4: audit / asset tables reference the device NodeId, not the pairing record (#1117)"

# 配对记录会被物理删除；审计（actor）与照片来源（asset.src_device）要永久可查，
# 所以只能挂设备档案的 NodeId。挂到 pairing_id 上，配对一删就悬空。
B4_SQL_RE='(?:CREATE|ALTER)\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?["`\[]?(?:audit_\w+|asset\w*)\b[^;]*\bpairing'
B4_RS_RE='\bpairing_id\b|\bREFERENCES\s+pairing\b'
VIOLATIONS_B4=$( {
  list_files "$ROOT/crates" -- '*.sql' | scan_files "$B4_SQL_RE" 1 i
  for f in crates/storage/src/audit_repo.rs crates/storage/src/asset_repo.rs; do
    [ -f "$ROOT/$f" ] && printf '%s\0' "$ROOT/$f"
  done | scan_files "$B4_RS_RE" 1 i
} | sort || true)

if [ -n "$VIOLATIONS_B4" ]; then
  echo "❌ B.4 VIOLATION: 审计与照片来源只挂设备 NodeId，不挂配对记录:"
  echo "$VIOLATIONS_B4" | awk -F'\t' '{print "   " $1 ":" $2}'
  FAIL=1
else
  echo "   ✅ B.4: clean"
fi

# ── B.5: authorization reads only the in-memory pairing copy ──

echo "==> B.5: authz points read the in-memory pairing copy, never the database (#1117)"

# 授权判定走 `Db::active_pairing`（内存副本，所有 Db 克隆共享一份，只由三个写
# 方法在事务提交后更新）。授权点直接查库会绕开副本——#1115 把正本换到钥匙串后，
# 库里只剩镜像，查库得到的就不是授权的依据。
B5_FILES="crates/daemon/src/authz.rs crates/daemon/src/router.rs crates/daemon/src/blobs_gate.rs crates/daemon/src/download.rs"
B5_RE='\.(?:get_device|list_devices|list_pairings)\s*\(|\bFROM(?:\s|\\)+(?:\\?["`\[])?pairing(?:\\?["`\]])?(?!\w)'
VIOLATIONS_B5=$(for f in $B5_FILES; do
  [ -f "$ROOT/$f" ] && printf '%s\0' "$ROOT/$f"
done | scan_files "$B5_RE" 2 i | sort || true)

if [ -n "$VIOLATIONS_B5" ]; then
  echo "❌ B.5 VIOLATION: 授权点只读 Db::active_pairing（内存副本），不查库:"
  echo "$VIOLATIONS_B5" | awk -F'\t' '{print "   " $1 ":" $2}'
  FAIL=1
else
  echo "   ✅ B.5: clean"
fi

# ── G1 / G5：平台边界（存量不增）──────────────────

echo "==> G1/G5: platform boundary (shell stays platform-blind; platform code lives in crates/platform)"

# 依赖倒置（里程碑 #9「桌面架构收口」）：业务只在 crates/，平台差异只在
# crates/platform，桌面壳只做 UI 与托管。B.2 只能看到 Rust 里的 `cfg`，下面
# 两条补它看不到的部分。
#
# G1 — apps/desktop 不得：
#   · 判断平台：`@tauri-apps/plugin-os`、navigator.platform/userAgent、
#     process.platform、`"macos"`/`"windows"`/`"linux"` 字面量比较、
#     std::env::consts::OS/FAMILY，以及匹配某个平台的 OS 报错原文；
#   · 读 HOME / USERPROFILE / LANG / LC_ALL / LC_MESSAGES 环境变量；
#   · 拼 plist 路径（`.plist`、LaunchAgents）。
#   平台信息只能来自 adapter 或 daemon 返回的字段。
#   扫描范围：src/**（js/ts/svelte）与 src-tauri/src/**（rs）；测试文件
#   （*.test.js、testSetup.js）不扫——它们不是壳的产品代码。
#   注释行不算（解释「为什么不读 HOME」的注释不该被拦）。
#
# G5 — crates/platform 之外的 crates/** 与 apps/** 的 Rust 不得：
#   · std::os::{unix,windows,linux,macos,android}；
#   · std::env::consts::OS/FAMILY；
#   · 依赖平台专属 crate（Cargo.toml）：windows、windows-sys、winapi、
#     winreg、objc/objc2*、cocoa、core-foundation*、nix；
#   · Command::new 调平台专属命令行工具：launchctl、schtasks、powershell、
#     osascript、systemctl、xdg-open、taskkill、reg、explorer、pmset、open。
#   （`cfg` 属性本身仍归 B.2。）
#
# 存量：命中项登记在 tools/arch-allowlist.txt（文件 + 规则 + 计数 + 理由）。
# 登记数必须与命中数精确相等：多了 = 新增越界（红）；少了 = 登记已过期，
# 要把数字改小或删条目（红）——白名单因此只能缩。条目与计数相对基线分支
# 也不许升（见 ratchet 一段）。永久例外（[permanent] 段，#998 安装位置闸门、
# #999 防睡眠这类客观平台差异）不计入白名单，但新增永久例外同样要 issue 拍板。
G1_RE='@tauri-apps/plugin-os|navigator\.(?:platform|userAgent|userAgentData)\b|process\.platform|process\.env\.(?:HOME|USERPROFILE|LANG)\b|["'"'"'`](?:macos|windows|linux|darwin|win32)["'"'"'`]|(?i:access is denied|being used by another process)|env::(?:var|var_os)\(\s*"(?:HOME|USERPROFILE|LANG|LC_ALL|LC_MESSAGES)"|env::consts::(?:OS|FAMILY)|\.plist\b|LaunchAgents'
G5_RS_RE='std::os::(?:unix|windows|linux|macos|android)\b|env::consts::(?:OS|FAMILY)|Command::new\(\s*"(?:launchctl|schtasks|powershell(?:\.exe)?|osascript|systemctl|xdg-open|taskkill|reg(?:\.exe)?|explorer(?:\.exe)?|pmset|open)"\s*,?\s*\)'
G5_TOML_RE='^[ \t]*(?:windows(?:-sys)?|winapi|winreg|objc2?(?:-[\w-]+)?|cocoa|core-foundation(?:-sys)?|nix)[ \t]*[=.]'

G1_HITS="$(new_tmp)"
{
  list_files "$ROOT/apps/desktop/src" -- '*.js' '*.mjs' '*.ts' '*.svelte' \
    | tr '\0' '\n' | { grep -vE '\.test\.(js|ts)$|/testSetup\.js$' || true; } | tr '\n' '\0' \
    | scan_files "$G1_RE" 1 '' | awk -F'\t' '{print "G1\t" $1 "\t" $2}'
  list_files "$ROOT/apps/desktop/src-tauri/src" -- '*.rs' \
    | scan_files "$G1_RE" 1 '' | awk -F'\t' '{print "G1\t" $1 "\t" $2}'
  { list_files "$ROOT/crates" "$ROOT/apps" -- '*.rs' \
      | tr '\0' '\n' | { grep -v '/crates/platform/' || true; } | tr '\n' '\0' \
      | scan_files "$G5_RS_RE" 1 ''
    list_files "$ROOT/crates" "$ROOT/apps" -- 'Cargo.toml' \
      | tr '\0' '\n' | { grep -v '/crates/platform/' || true; } | tr '\n' '\0' \
      | scan_files "$G5_TOML_RE" 1 ''
  } | awk -F'\t' '{print "G5\t" $1 "\t" $2}'
} | sort -t"$(printf '\t')" -k1,1 -k2,2 -k3,3n >"$G1_HITS"

# 把白名单规范化为 TSV：段 \t 文件 \t 规则 \t 计数 \t 理由。出错时输出 ERR 行。
normalize_allow() { # <白名单文件>
  awk -F'|' -v valid_rules="$RATCHET_RULES" '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    BEGIN {
      n = split(valid_rules, vr, /[ \t]+/)
      for (i = 1; i <= n; i++) if (vr[i] != "") known[vr[i]] = 1
    }
    /^[ \t]*(#|$)/ { next }
    /^\[ratchet\][ \t]*$/    { sect = "ratchet"; next }
    /^\[permanent\][ \t]*$/  { sect = "permanent"; next }
    {
      if (sect == "") { print "ERR\t第 " NR " 行在 [ratchet]/[permanent] 段之前"; next }
      f = trim($1); r = trim($2)
      if (sect == "ratchet") {
        if (NF < 4) { print "ERR\t第 " NR " 行格式应为 文件 | 规则 | 计数 | 理由"; next }
        c = trim($3); reason = trim($4)
        if (c !~ /^[0-9]+$/ || c + 0 < 1) { print "ERR\t第 " NR " 行计数必须是正整数：" c; next }
      } else {
        if (NF < 3) { print "ERR\t第 " NR " 行格式应为 文件 | 规则 | 理由"; next }
        c = "-"; reason = trim($3)
      }
      if (f == "" || r == "" || reason == "") { print "ERR\t第 " NR " 行有空字段"; next }
      if (!(r in known)) { print "ERR\t第 " NR " 行未知规则：" r "（允许：" valid_rules "）"; next }
      print sect "\t" f "\t" r "\t" c "\t" reason
    }' "$1"
}

check_allowlist_slice() { # <rule_re> <hits_file> <label> <hint>
  local rule_re="$1" hits_file="$2" label="$3" hint="$4"
  local slice_allow gate_out gate_rc n_ratchet n_perm
  slice_allow="$(new_tmp)"
  gate_out="$(new_tmp)"
  awk -F'\t' -v re="$rule_re" '$1 != "ERR" && $3 ~ re' "$ALLOW_N" >"$slice_allow"
  awk -F'\t' '
    FILENAME == ARGV[1] {
      key = $2 SUBSEP $3
      if (key in sect) next
      sect[key] = $1; cnt[key] = $4; file[key] = $2; rule[key] = $3; next
    }
    {
      key = $2 SUBSEP $1
      actual[key]++
      lines[key] = lines[key] " " $3
    }
    END {
      for (key in actual) {
        if (!(key in sect)) {
          split(key, p, SUBSEP)
          print "❌ " p[2] " VIOLATION（未登记的新越界）：" p[1] " 行" lines[key]
          bad = 1
        } else if (sect[key] == "ratchet" && actual[key] > cnt[key]) {
          split(key, p, SUBSEP)
          printf "❌ %s VIOLATION（新增越界）：%s 登记 %d 处，实际 %d 处，行%s\n", p[2], p[1], cnt[key], actual[key], lines[key]
          bad = 1
        } else if (sect[key] == "ratchet" && actual[key] < cnt[key]) {
          split(key, p, SUBSEP)
          printf "❌ %s 白名单过期：%s 登记 %d 处，实际只剩 %d 处——把计数改小（或在清零时删条目）\n", p[2], p[1], cnt[key], actual[key]
          bad = 1
        }
      }
      for (key in sect) if (!(key in actual)) {
        printf "❌ %s 白名单过期：%s 已无命中（%s 段）——删掉这条\n", rule[key], file[key], sect[key]
        bad = 1
      }
      exit bad
    }' "$slice_allow" "$hits_file" >"$gate_out" && gate_rc=0 || gate_rc=$?
  if [ "$gate_rc" -ne 0 ]; then
    cat "$gate_out"
    [ -n "$hint" ] && echo "   $hint"
    FAIL=1
  else
    n_ratchet=$(awk -F'\t' '$1=="ratchet"{s+=$4} END{print s+0}' "$slice_allow")
    n_perm=$(awk -F'\t' '$1=="permanent"{n++} END{print n+0}' "$slice_allow")
    if [ "$n_ratchet" -eq 0 ] && [ "$n_perm" -eq 0 ]; then
      echo "   ✅ ${label}: clean"
    else
      echo "   ✅ ${label}: 无新增越界（白名单存量 ${n_ratchet} 处，永久例外 ${n_perm} 条）"
    fi
  fi
}

ALLOW_READY=0
ALLOW_N="$(new_tmp)"
if [ "$REPORT_ONLY" != "1" ]; then
  if [ ! -f "$ALLOWLIST" ]; then
    echo "❌ G1/G5: 找不到白名单 ${ALLOWLIST#"$ROOT"/}（门禁不能在没有账本的情况下放行）"
    FAIL=1
  else
    normalize_allow "$ALLOWLIST" >"$ALLOW_N"
    ALLOW_META_OUT="$(new_tmp)"
    if awk -F'\t' '
      $1 == "ERR" { print "❌ 白名单格式错误：" $2; bad = 1; next }
      {
        key = $2 SUBSEP $3
        if (key in seen) { print "❌ 白名单重复条目：" $2 " | " $3; bad = 1 }
        seen[key] = 1
      }
      END { exit bad }' "$ALLOW_N" >"$ALLOW_META_OUT"; then
      :
    else
      cat "$ALLOW_META_OUT"
      FAIL=1
    fi
    ALLOW_READY=1
  fi
fi

if [ "$REPORT_ONLY" != "1" ] && [ "$ALLOW_READY" = "1" ]; then
  check_allowlist_slice '^(G1|G5)$' "$G1_HITS" "G1/G5" ""
fi

# ── G4：壳不写 config.toml（#1045）─────────────────

echo "==> G4: desktop shell never writes config.toml (the daemon's IPC method config.set_library is the only writer)"

# S-5（里程碑 #9）：config.toml 的写者只有 daemon（#1042；#1115 起只经 IPC
# `config.set_library`，CLI 子命令已删），壳只调它。壳里曾有第二份写入实现
# （render_config / merge_library_dir …），与 daemon 两份拷贝漂移出过
# DESK-27 / DESK-46 / DESK-49 三次事故。
#
# G4 拦 apps/desktop/src-tauri/src/**/*.rs 产品代码（注释与文件尾部的
# `#[cfg(test)]` 模块不算）里的三类写法，**不看函数名**——改名绕不过去：
#   ① 同一条语句（不跨 ; 与 {}）里既有写文件的 API（fs::write / File::create / OpenOptions /
#      fs::rename / fs::copy / write_all）又出现 `config.toml`；
#   ② config 的键写成模板字面量：`data_dir = …` / `bind_addr = …` /
#      `relay_urls = …`（渲染 config 文本）；
#   ③ 序列化 TOML：`toml::to_string*` / `toml::ser` / `toml_edit` /
#      `toml::Value::String(…).to_string()`（壳只读 config，读用 `toml::Table`）。
# 已知限制：①只认同一条语句，先把路径存进变量、下一条语句再写的绕法拦不到——
# 但真要写出 config 内容就绕不开 ②（模板）或 ③（序列化）；这是「防止回流」的
# 门禁，不是对恶意绕过的证明。
# 无白名单：这是「零容忍」规则，不存在存量。自测：tools/test-arch-check.sh。
G4_WRITE='(?:fs::write|File::create|OpenOptions|fs::rename|fs::copy|\bwrite_all)'
G4_RE="${G4_WRITE}\\b[^;{}]*config\\.toml|config\\.toml[^;{}]*${G4_WRITE}|\\b(?:data_dir|bind_addr|relay_urls)\\s*=\\s*[{\\[\\\\\"']|toml::(?:to_string|to_string_pretty|ser)\\b|\\btoml_edit\\b|toml::Value::String\\([^;]*\\)\\s*\\.to_string"
G4_HITS=$(list_files "$ROOT/apps/desktop/src-tauri/src" -- '*.rs' | scan_files "$G4_RE" 2 '' | sort || true)
if [ -z "$G4_HITS" ]; then
  echo "   ✅ G4: clean"
else
  printf '%s\n' "$G4_HITS" | awk -F'\t' '{print "❌ G4 VIOLATION（壳不许写 config.toml，改调 daemon 的 IPC config.set_library）：" $1 " 行 " $2}'
  FAIL=1
fi

# ── G2: no hosting code in the core（#1046）─────────
#
# S3（盘点 §5）：进程守护——谁拉起 daemon、开机自启登记、服务管理器、更新后
# 恢复——属于各平台的发行层（mac/Win 是 apps/desktop，Linux 交给 systemd /
# Docker），核心只承诺「可被托管」。daemon 曾在接管旧实例后自己重装开机自启
# 登记（S-9 核查的两处之一），#1046 删除；G2 防它回流。
#
# G3 只看「入口」（HostingAdapter / platform::hosting 这两个名字）；G2 看
# 「动作」——绕开入口（例如以后有人往 PlatformAdapter 上加同名方法、或直接
# 拼 launchctl 命令）也拦得住：
#   ① 以方法调用形式出现托管端口的任一方法（`.install_autostart(` …）。清单与
#      crates/platform 里 `trait HostingAdapter` 的方法一一对应，自测
#      （tools/test-arch-check.sh）逐个核对，trait 加方法而这里没加会红；
#   ② 托管类型：AutostartRegistration / AutostartReconcile / ResidentRestart /
#      ServiceMode / KillOutcome；
#   ③ 托管机制的名字：LaunchAgents、launchctl、schtasks、kickstart。
# 扫 crates/**（除 crates/platform）的 Rust，去掉注释（讲「为什么不在这里做」
# 的注释不算）。无白名单：现存命中为零。
G2_METHODS='autostart_installed|autostart_reconcile_allowed|autostart_registration|autostart_registration_current|autostart_restore_when_missing|bundled_daemon_path|daemon_config_dir|daemon_executable_name|install_autostart|install_location_hint_key|installed_bundle_version|installer_marker_dir|is_install_location|kickstart_shell_agent|pause_resident_daemon|reconcile_autostart|register_shell_agent|register_shell_login_item|resident_daemon_pid|resident_stopped_on_request|restart_resident_daemon|rewrite_autostart|service_mode|service_stop_switch|shell_agent_label|shell_agent_registered_exec|shell_agent_started_us|stop_daemon|uninstall_autostart'
G2_RE="\\.(?:${G2_METHODS})\\s*\\(|\\b(?:AutostartRegistration|AutostartReconcile|ResidentRestart|ServiceMode|KillOutcome)\\b|\\b(?:LaunchAgents|launchctl|schtasks|kickstart)\\b"
echo "==> G2: no hosting code in the core (hosting belongs to the distribution layer)"
G2_HITS=$(list_files "$ROOT/crates" -- '*.rs' \
  | tr '\0' '\n' | { grep -v '/crates/platform/' || true; } | tr '\n' '\0' \
  | scan_files "$G2_RE" 1 '' | sort || true)
if [ -z "$G2_HITS" ]; then
  echo "   ✅ G2: clean"
else
  printf '%s\n' "$G2_HITS" | awk -F'\t' '{print "❌ G2 VIOLATION（核心里出现托管代码，托管归发行层 apps/desktop）：" $1 " 行 " $2}'
  FAIL=1
fi

# ── G3: core depends only on the capability trait ───
#
# S-9（#1043）：`PlatformAdapter` 拆成「平台能力」（PlatformAdapter，经
# platform::adapter() 拿）和「托管」（HostingAdapter，经 platform::hosting()
# 拿）两个 trait。核心只依赖前者：开机自启、服务管理器、结束进程、安装位置
# 这些托管能力只给桌面发行层（apps/desktop）用。
#
# 编译期已经挡了一层：adapter() 返回 `impl PlatformAdapter`，看不到托管方法。
# 所以门禁只需守住「入口」——crates/**（除 crates/platform）的 Rust 里不许出现
# `HostingAdapter` 这个名字、不许调 `platform::hosting`（含 `use platform::{…,
# hosting}` 的跨行写法）。注释不算。
#
# 模式：先「只报告」再切阻断（盘点 §5 P 段的门禁上线规矩）。原先仅剩的命中
# （daemon main.rs 接管后重装开机自启）已随 #1046（S-11）删除，默认切为 enforce；
# `ARCH_G3_MODE=report` 只留给自测。
G3_DEFAULT_MODE=enforce
G3_MODE="${ARCH_G3_MODE:-$G3_DEFAULT_MODE}"
echo "==> G3: core crates depend only on the capability trait (no HostingAdapter)"
G3_RE='\bHostingAdapter\b|\bplatform::hosting\b|\buse\s+platform::\{[^}]*\bhosting\b'
G3_HITS=$(list_files "$ROOT/crates" -- '*.rs' \
  | tr '\0' '\n' | { grep -v '/crates/platform/' || true; } | tr '\n' '\0' \
  | scan_files "$G3_RE" 1 '')
if [ -z "$G3_HITS" ]; then
  echo "   ✅ G3: clean"
elif [ "$G3_MODE" = "enforce" ]; then
  printf '%s\n' "$G3_HITS" | awk -F'\t' '{print "❌ G3 VIOLATION（核心引用了托管 trait）：" $1 " 行 " $2}'
  FAIL=1
else
  printf '%s\n' "$G3_HITS" | awk -F'\t' '{print "   ⚠️  G3（只报告）：" $1 " 行 " $2}'
  echo "   ℹ️  G3 处于只报告模式（ARCH_G3_MODE=report）"
fi

# ── M.1: iOS UI layer PhotoKit isolation (#1990-1) ─────────────────
#
# iOS 界面目录（App, Home, Photos, Pairing, Diagnostics, Design）不得直调系统
# PhotoKit 底层（import Photos、PHPhotoLibrary、PHAsset）。所有系统相册操作必须
# 经端口（MediaLibrary / Ports.swift）下沉到媒体实现层（Live/ / PPassMedia）。
#
# 注释行不计（strip=1）。允许 PhotosUI（进程外 PHPickerViewController 选择器，无需相册权限）。
# 无白名单，零容忍。
echo "==> M.1: iOS UI PhotoKit isolation (apps/ios/PPass/{App,Home,Photos,Pairing,Diagnostics,Design})"
M1_RE='(?:^|\n)\s*import\s+Photos\b|\bPHPhotoLibrary\b|\bPHAsset\w*\b'
M1_DIRS=()
for d in App Home Photos Pairing Diagnostics Design; do
  [ -d "$ROOT/apps/ios/PPass/$d" ] && M1_DIRS+=("$ROOT/apps/ios/PPass/$d")
done
M1_HITS=""
if [ ${#M1_DIRS[@]} -gt 0 ]; then
  M1_HITS=$(list_files "${M1_DIRS[@]}" -- '*.swift' \
    | scan_files "$M1_RE" 1 '' | sort || true)
fi

if [ -z "$M1_HITS" ]; then
  echo "   ✅ M.1: clean"
else
  printf '%s\n' "$M1_HITS" | awk -F'\t' '{print "❌ M.1 VIOLATION（iOS UI 目录直接调用 PhotoKit 底层，改调媒体抽象层）：" $1 " 行 " $2}'
  FAIL=1
fi

# ── M.2: Android UI layer MediaStore / ContentResolver isolation (#1990-1) ──
#
# Android UI 目录（apps/android/**/src/main/**/ui/**）不得直接导入或使用
# android.provider.MediaStore 或 android.content.ContentResolver。所有相册查询、
# 保存、缩略图解码必须下沉到媒体/备份层（com.hawkeyexb.ppass.backup.*），UI 只调上层抽象接口。
#
# 注释行不计（strip=1）。无白名单，零容忍。
echo "==> M.2: Android UI MediaStore/ContentResolver isolation (apps/android/**/ui/**)"
M2_RE='(?:^|\n)\s*import\s+android\.(?:provider\.MediaStore|content\.ContentResolver)\b|\bandroid\.(?:provider\.MediaStore|content\.ContentResolver)\b|\bMediaStore\b|\bContentResolver\b'
M2_DIRS=()
if [ -d "$ROOT/apps/android" ]; then
  while IFS= read -r -d '' udir; do
    M2_DIRS+=("$udir")
  done < <(find "$ROOT/apps/android" -path "*/src/main/*" -type d -name "ui" -print0)
fi
M2_HITS=""
if [ ${#M2_DIRS[@]} -gt 0 ]; then
  M2_HITS=$(list_files "${M2_DIRS[@]}" -- '*.kt' '*.java' \
    | scan_files "$M2_RE" 1 '' | sort || true)
fi

if [ -z "$M2_HITS" ]; then
  echo "   ✅ M.2: clean"
else
  printf '%s\n' "$M2_HITS" | awk -F'\t' '{print "❌ M.2 VIOLATION（Android UI 目录直接调用 MediaStore/ContentResolver，改调媒体抽象层）：" $1 " 行 " $2}'
  FAIL=1
fi

echo "==> M.3: UI reads derived connection state"
# 点号访问允许跨行缩进（#1990 跟进项 #2）：`model\n  .pairingLost` 与
# `timeline\n  ?.state` 必须同样命中。scan_files 用 perl -0777 整文件扫描，
# 所以这里的换行断言能跨行；逐行 grep 会漏掉这种写法。
#
# 只认「换行 + 缩进」这一种空白：Swift 的 `case .pairingLost` 是枚举分支、
# 不是读字段，同行空格写法不能算命中（否则一个 switch 就误报一串）。
M3_RAW='\b(?!case\b)[A-Za-z_]\w*\??(?:[ \t]*\n\s*)?\.(?:pairingLost|liveState)\b'
M3_ANDROID="$M3_RAW|\btimeline\s*\??\s*\.\s*state\b"
M3_HITS=$(
  {
    list_files "$ROOT/apps/android" -- '*.kt' '*.java' \
      | perl -0ne 'print if m{/src/main/.+(?:/ui/|/MainActivity\.kt\x00\z)}' \
      | scan_files "$M3_ANDROID" 1 ''
    if [ ${#M1_DIRS[@]} -gt 0 ]; then
      list_files "${M1_DIRS[@]}" -- '*.swift' \
        | perl -0ne 'print unless m{/PPass/App/AppModel\.swift\x00\z}' \
        | scan_files "$M3_RAW" 1 ''
    fi
  } | sort
)
if [ -z "$M3_HITS" ]; then
  echo "   ✅ M.3: clean"
else
  printf '%s\n' "$M3_HITS" | awk -F'\t' '{print "M.3 VIOLATION: read the derived connection state: " $1 ":" $2}'
  FAIL=1
fi

# ── M.4: 移动端业务视图禁写裸字号（#1990-4）──────────────
#
# 字号属于品牌 token，不许在业务视图里写死。Android 统一走
# MaterialTheme.typography，iOS 统一走 PPFont；token 的定义处（Android
# ui/theme/、Theme.kt / Tokens.kt，iOS Design 目录）是字号的唯一来源，
# 不在扫描范围。
#
# 为什么是门禁而不是测试：裸字号是「写下去就回不去」的样式回归，行为测试
# 看不出字号从 token 漂成字面量。自测：tools/test-arch-check.sh（正反例）。
#
# Android 存量棘轮：迁移是分卡的，未迁移的业务视图里还留着裸字号，不能
# 一刀切零容忍。下面按文件登记当前上限，规则是「只降不升、且必须精确」：
#   命中数 == 上限 → 通过（没动）；
#   命中数  > 上限 → 新增裸字号，报红；
#   命中数  < 上限 → 有人迁移了一部分却没收紧棘轮，同样报红，逼着把这一
#                    行改小（清零就整行删掉）。文件整体不存在时跳过：自测
#                    的临时根里没有这些真实文件，无法判定「下降」。
# 不在表里的文件（含新文件、已迁移的 FolderScreen.kt）上限视为 0，出现即红。
M4_ANDROID_RE='fontSize\s*=\s*[0-9]+(?:\.[0-9]+)?\.sp'
M4_ANDROID_STOCK=$(cat <<'STOCK'
apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/BucketScreen.kt	6
apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/DecisionScreen.kt	3
apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/HomeNotices.kt	5
apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/HomeScreen.kt	39
apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/IdentityGate.kt	3
apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/Onboarding.kt	10
apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/PairCode.kt	1
apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/PhotosScreen.kt	10
apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/ScanScreen.kt	11
apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/TwoTabs.kt	1
apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/UpdateDialog.kt	3
apps/android/app/src/main/java/com/hawkeyexb/ppass/ui/VideoScreen.kt	2
STOCK
)
echo "==> M.4: mobile business views use typography tokens, not raw font sizes"
M4_ANDROID_FILES=$(mktemp)
{
  if [ ${#M2_DIRS[@]} -gt 0 ]; then
    list_files "${M2_DIRS[@]}" -- '*.kt'
  fi
  if [ -d "$ROOT/apps/android/app/src/main/java" ]; then
    list_files "$ROOT/apps/android/app/src/main/java" -- 'MainActivity.kt'
  fi
} | perl -0ne 'print unless $seen{$_}++' >"$M4_ANDROID_FILES"
M4_ANDROID_HITS=""
if [ -s "$M4_ANDROID_FILES" ]; then
  M4_ANDROID_HITS=$(perl -0ne 'print unless m{/ui/theme/|/(?:Theme|Tokens)\.kt\x00\z}' <"$M4_ANDROID_FILES" \
    | scan_files "$M4_ANDROID_RE" 1 '' 1 | sort -t"$(printf '\t')" -k1,1 -k2,2n || true)
fi

# 存量表的两个视图：全部条目（判「新文件」用）与树上真实存在的条目（判「超限 / 未收紧」用）。
M4_STOCK_ALL=$(mktemp)
M4_STOCK_PRESENT=$(mktemp)
M4_COUNTS=$(mktemp)
M4_NEW_LIST=$(mktemp)
printf '%s\n' "$M4_ANDROID_STOCK" | sed '/^[[:space:]]*$/d' >"$M4_STOCK_ALL"
while IFS="$(printf '\t')" read -r f max; do
  [ -n "$f" ] && [ -e "$ROOT/$f" ] && printf '%s\t%s\n' "$f" "$max"
done <"$M4_STOCK_ALL" >"$M4_STOCK_PRESENT"
printf '%s\n' "$M4_ANDROID_HITS" | sed '/^[[:space:]]*$/d' | cut -f1 \
  | sort | uniq -c | awk '{print $2 "\t" $1}' | sort >"$M4_COUNTS"
awk -F'\t' 'NR==FNR { max[$1]=1; next } !($1 in max) { print $1 }' \
  "$M4_STOCK_ALL" "$M4_COUNTS" | sort -u >"$M4_NEW_LIST"

M4_ANDROID_RATCHET=$(
  awk -F'\t' '
    NR==FNR { max[$1] = $2 + 0; next }
    { actual[$1] = $2 + 0 }
    END {
      for (f in max) {
        a = (f in actual) ? actual[f] : 0
        if (a > max[f]) printf "over\t%s\t%d\t%d\n", f, a, max[f]
        else if (a < max[f]) printf "loose\t%s\t%d\t%d\n", f, a, max[f]
      }
    }' "$M4_STOCK_PRESENT" "$M4_COUNTS" | sort
)
M4_ANDROID_NEW_HITS=""
if [ -s "$M4_NEW_LIST" ]; then
  M4_HITS_FILE=$(mktemp)
  printf '%s\n' "$M4_ANDROID_HITS" | sed '/^[[:space:]]*$/d' >"$M4_HITS_FILE"
  # 同一行可能有多处命中，报错按行去重，别把同一行打印两遍。
  M4_ANDROID_NEW_HITS=$(awk -F'\t' 'NR==FNR { newf[$1]=1; next } ($1 in newf) && !seen[$0]++' \
    "$M4_NEW_LIST" "$M4_HITS_FILE" | sort -t"$(printf '\t')" -k1,1 -k2,2n)
  rm -f "$M4_HITS_FILE"
fi
rm -f "$M4_STOCK_ALL" "$M4_STOCK_PRESENT" "$M4_COUNTS" "$M4_NEW_LIST"

M4_IOS_DIRS=()
for d in App Home Photos Pairing Diagnostics; do
  [ -d "$ROOT/apps/ios/PPass/$d" ] && M4_IOS_DIRS+=("$ROOT/apps/ios/PPass/$d")
done
M4_IOS_RE='(?:\.system\(\s*size\s*:|\bPPFont\.icon\s*\()'
M4_IOS_HITS=""
if [ ${#M4_IOS_DIRS[@]} -gt 0 ]; then
  M4_IOS_HITS=$(list_files "${M4_IOS_DIRS[@]}" -- '*.swift' \
    | scan_files "$M4_IOS_RE" 1 '' | sort -t"$(printf '\t')" -k1,1 -k2,2n || true)
fi

if [ -z "$M4_ANDROID_RATCHET" ] && [ -z "$M4_ANDROID_NEW_HITS" ] && [ -z "$M4_IOS_HITS" ]; then
  echo "   ✅ M.4: clean"
else
  if [ -n "$M4_ANDROID_RATCHET" ]; then
    printf '%s\n' "$M4_ANDROID_RATCHET" | while IFS="$(printf '\t')" read -r kind f a m; do
      case "$kind" in
        over)  printf '❌ M.4 VIOLATION（存量文件新增裸字号，上限 %s，实际 %s）：%s\n' "$m" "$a" "$f" ;;
        loose) printf '❌ M.4 存量已下降（上限 %s，实际 %s）——请同步收紧 tools/arch-check.sh 的 M.4 存量上限（清零则删行）：%s\n' "$m" "$a" "$f" ;;
      esac
    done
  fi
  if [ -n "$M4_ANDROID_NEW_HITS" ]; then
    printf '%s\n' "$M4_ANDROID_NEW_HITS" \
      | awk -F'\t' '{print "❌ M.4 VIOLATION（业务视图新增裸字号，Android 改 MaterialTheme.typography / iOS 改 PPFont）：" $1 " 行 " $2}'
  fi
  if [ -n "$M4_IOS_HITS" ]; then
    printf '%s\n' "$M4_IOS_HITS" \
      | awk -F'\t' '{print "❌ M.4 VIOLATION（业务视图新增裸字号，Android 改 MaterialTheme.typography / iOS 改 PPFont）：" $1 " 行 " $2}'
  fi
  FAIL=1
fi

# ── M.5: 移动端次级页禁手搓返回顶栏（#1990-4）────────────
#
# 返回导航与次级页顶栏优先用平台原生控件：Android Material3 TopAppBar，
# iOS SwiftUI .toolbar。判据按文件：出现返回控件就必须有原生顶栏；iOS 还
# 禁止「隐藏系统导航栏 + 手搓 chevron.left」这种假原生。
#
# 「返回控件」不只 ArrowBack 图标：ChevronLeft / KeyboardArrowLeft /
# ArrowBackIos 图标，iOS 的 chevron.left / chevron.backward 都算——只认一个
# 图标会漏掉同一件事的其它写法（#2011 评审实测：ManualPairScreen 用
# Text("‹") 手搓顶栏，旧判据全绿）。手写的 ‹ / 〈 文字字形是顶替图标用的，
# 任何页面都不该出现，不因为旁边有 TopAppBar 就放行。
#
# 豁免（全屏深色媒体预览浮层，本身没有标准导航栏）：Android
# PhotosScreen.kt / VideoScreen.kt，iOS MediaViewer.swift。
#
# 自测：tools/test-arch-check.sh（正反例 + 豁免样例）。
echo "==> M.5: secondary pages use native top bars (Android TopAppBar / iOS .toolbar)"
M5_ANDROID_HITS=""
if [ -s "$M4_ANDROID_FILES" ]; then
  M5_LIST=$(mktemp)
  perl -0ne 'print unless m{/(?:PhotosScreen|VideoScreen)\.kt\x00\z}' <"$M4_ANDROID_FILES" >"$M5_LIST"
  if [ -s "$M5_LIST" ]; then
    M5_ANDROID_HITS=$(xargs -0 perl -0777 -e '
      my $root = shift;
      for my $f (@ARGV) {
        open(my $fh, "<", $f) or next;
        local $/; my $t = <$fh>; close $fh;
        $t =~ s{/\*.*?\*/}{ my $s = $&; $s =~ s/[^\n]/ /g; $s }gse;
        $t =~ s{//[^\n]*}{}g;
        my $icon = qr{Icons\.(?:AutoMirrored\.)?(?:Filled|Outlined|Rounded|Sharp|TwoTone|Default)\.(?:ArrowBack|ArrowBackIos|KeyboardArrowLeft|ChevronLeft)\b};
        my $glyph = qr{"‹"|"〈"};
        my $top = qr{\b(?:CenterAligned|Medium|Large)?TopAppBar\b};
        (my $rel = $f) =~ s{^\Q$root\E/}{};
        if ($t =~ $glyph) {
          my $ln = (substr($t, 0, $-[0]) =~ tr/\n//) + 1;
          print "$rel\t$ln\n";
          next;
        }
        my @icons;
        while ($t =~ /$icon/g) { push @icons, $-[0]; }
        next unless @icons;
        # #2018：多页文件按函数作用域判定——每个含返回图标的 fun 内部必须自带 TopAppBar，
        # 不因同文件其它页面有 TopAppBar 而整文件放行。
        my @spans;
        while ($t =~ /\bfun\b[^{;]*\{/g) {
          my $start = $-[0];
          my $open = $+[0] - 1;
          my $depth = 1;
          my $p = $open + 1;
          my $len = length($t);
          while ($p < $len && $depth > 0) {
            my $c = substr($t, $p, 1);
            if ($c eq "{") { $depth++; }
            elsif ($c eq "}") { $depth--; }
            $p++;
          }
          push @spans, [$start, $p];
        }
        for my $pos (@icons) {
          my $enclosing;
          for my $sp (@spans) {
            next unless $sp->[0] <= $pos && $pos < $sp->[1];
            if (!defined($enclosing) || ($sp->[1] - $sp->[0]) < ($enclosing->[1] - $enclosing->[0])) {
              $enclosing = $sp;
            }
          }
          my $scope = defined($enclosing) ? substr($t, $enclosing->[0], $enclosing->[1] - $enclosing->[0]) : $t;
          next if $scope =~ $top;
          my $ln = (substr($t, 0, $pos) =~ tr/\n//) + 1;
          print "$rel\t$ln\n";
          last;
        }
      }' "$ROOT" <"$M5_LIST" | sort -t"$(printf '\t')" -k1,1 -k2,2n || true)
  fi
  rm -f "$M5_LIST"
fi
rm -f "$M4_ANDROID_FILES"
M5_IOS_HITS=""
if [ ${#M4_IOS_DIRS[@]} -gt 0 ]; then
  M5_IOS_LIST=$(mktemp)
  list_files "${M4_IOS_DIRS[@]}" -- '*.swift' \
    | perl -0ne 'print unless m{/MediaViewer\.swift\x00\z}' >"$M5_IOS_LIST"
  if [ -s "$M5_IOS_LIST" ]; then
    M5_IOS_HITS=$(xargs -0 perl -0777 -e '
      my $root = shift;
      for my $f (@ARGV) {
        open(my $fh, "<", $f) or next;
        local $/; my $t = <$fh>; close $fh;
        $t =~ s{^[ \t]*(?://|/\*|\*(?:\s|\z))[^\n]*}{}mg;
        my $icon = qr{chevron\.(?:left|backward)\b};
        my $glyph = qr{"‹"|"〈"};
        my $i;
        if ($t =~ $glyph) {
          # 同 Android：手写的 ‹ / 〈 是顶替图标用的文字字形，任何页面都不该出现。
          $i = $-[0];
        } elsif ($t =~ $icon) {
          my $hidden = ($t =~ /\.toolbar\(\s*\.hidden\s*,\s*for\s*:\s*\.navigationBar\s*\)/) ? 1 : 0;
          my $native = ($t =~ /\.toolbar\b/) ? 1 : 0;
          next if $native && !$hidden;
          $i = $-[0];
        } else {
          next;
        }
        my $ln = (substr($t, 0, $i) =~ tr/\n//) + 1;
        (my $rel = $f) =~ s{^\Q$root\E/}{};
        print "$rel\t$ln\n";
      }' "$ROOT" <"$M5_IOS_LIST" | sort -t"$(printf '\t')" -k1,1 -k2,2n || true)
  fi
  rm -f "$M5_IOS_LIST"
fi

if [ -z "$M5_ANDROID_HITS" ] && [ -z "$M5_IOS_HITS" ]; then
  echo "   ✅ M.5: clean"
else
  { printf '%s\n' "$M5_ANDROID_HITS"; printf '%s\n' "$M5_IOS_HITS"; } | sed '/^$/d' \
    | awk -F'\t' '{print "❌ M.5 VIOLATION（手搓返回顶栏，改用平台原生顶栏）：" $1 " 行 " $2}'
  FAIL=1
fi

# ── T.1: 测试代码禁新增通配地址监听（#2445 INV-2）────────
echo "==> T.1: test code must not add wildcard bind addresses (0.0.0.0 / UNSPECIFIED / [::]:port)"
T1_RE='0\.0\.0\.0|\bIpv4Addr::UNSPECIFIED\b|\bIpv6Addr::UNSPECIFIED\b|\bIpv4Addr::new\s*\(\s*0\s*,\s*0\s*,\s*0\s*,\s*0\s*\)|\b(?:SocketAddr(?:V4)?|Ipv4Addr)::from\s*\(\s*\(?\s*\[\s*0\s*,\s*0\s*,\s*0\s*,\s*0\s*\]|\bINADDR_ANY\b|\[::\]\s*:\s*[0-9]+'
T1_HITS="$(new_tmp)"
scan_test_code "$T1_RE" 1 'rs|kt|java|swift|js|mjs|ts' 'T.1' | sort -t"$(printf '\t')" -k1,1 -k2,2 -k3,3n >"$T1_HITS"
if [ "$REPORT_ONLY" != "1" ] && [ "$ALLOW_READY" = "1" ]; then
  check_allowlist_slice '^T\.1$' "$T1_HITS" "T.1" "测试监听请改用 127.0.0.1:0 / Ipv4Addr::LOCALHOST / [::1]:0，防止 macOS 防火墙连环弹窗。"
fi

# ── T.2: 空壳 UI 尺寸断言拦截（#2445 INV-3）────────────────
echo "==> T.2: test code must not add empty UI bounds/frame > 0 assertions"
T2_RE='\b(?:bounds|frame)(?:\.size)?\.(?:height|width)\s*>\s*0(?:\.0+)?(?![0-9.])|(?:XCTAssertGreaterThan|XCTAssertNotEqual|assertThat|expect)\s*\([^;{}\n]*\b(?:bounds|frame|getBoundingClientRect\s*\(\s*\))(?:\.size)?\.(?:height|width)\b[^;{}\n]*(?:,\s*0(?:\.0+)?(?![0-9.])|\.toBeGreaterThan\s*\(\s*0(?:\.0+)?\s*\)|\.isGreaterThan\s*\(\s*0(?:\.0+)?\s*\))'
T2_HITS="$(new_tmp)"
scan_test_code "$T2_RE" 0 'swift|kt|java|js|mjs|ts|rs' 'T.2' | sort -t"$(printf '\t')" -k1,1 -k2,2 -k3,3n >"$T2_HITS"
if [ "$REPORT_ONLY" != "1" ] && [ "$ALLOW_READY" = "1" ]; then
  check_allowlist_slice '^T\.2$' "$T2_HITS" "T.2" "UI 测试应断言真实文案、元素或最小尺寸/状态变化，禁止纯 bounds/frame > 0 空壳断言。"
fi

# ── T.3: iOS 无锁 CheckedContinuation / Task.yield() 脆测拦截（#2445 INV-3）──
echo "==> T.3: iOS Swift tests must guard CheckedContinuation with lock/actor and avoid Task.yield()"
T3_HITS=""
if [ -d "$ROOT/apps/ios" ]; then
  ensure_test_file_caches
  T3_LIST="$(new_tmp)"
  if [ -s "$CACHE_TEST_FILES" ]; then
    ROOT_ARG="$ROOT" perl -0ne '
      my $f = $_; chomp $f;
      print "$f\0" if $f =~ m{^\Q$ENV{ROOT_ARG}\E/apps/ios/.*\.swift\z};
    ' <"$CACHE_TEST_FILES" >"$T3_LIST"
  fi
  if [ -s "$T3_LIST" ]; then
    T3_HITS=$(xargs -0 perl -0777 -e '
      my $root = shift;
      for my $f (@ARGV) {
        open(my $fh, "<", $f) or next;
        local $/; my $t = <$fh>; close $fh;
        $t =~ s{/\*.*?\*/}{ my $s = $&; $s =~ s/[^\n]/ /g; $s }gse;
        $t =~ s{^[ \t]*(?://|/\*|\*(?:\s|\z))[^\n]*}{}mg;
        next unless $t =~ /\b(?:(?:Checked|Unsafe)Continuation|with(?:Checked|Unsafe)(?:Throwing)?Continuation)\b/;
        my $ln = (substr($t, 0, $-[0]) =~ tr/\n//) + 1;
        (my $rel = $f) =~ s{^\Q$root\E/}{};
        if ($t =~ /\bTask\.yield\s*\(/) {
          print "$rel\t$ln\t混用 CheckedContinuation 与 Task.yield()\n";
        } elsif ($t !~ /\b(?:NSLock|OSAllocatedUnfairLock|os_unfair_lock|NSRecursiveLock|Locked\s*<|actor\s+\w+|DispatchQueue|DispatchSemaphore)\b/) {
          print "$rel\t$ln\tCheckedContinuation 缺少显式锁或 actor 同步保护\n";
        }
      }
    ' "$ROOT" <"$T3_LIST" | sort -t"$(printf '\t')" -k1,1 -k2,2n || true)
  fi
fi
if [ -z "$T3_HITS" ]; then
  echo "   ✅ T.3: clean"
else
  printf '%s\n' "$T3_HITS" | awk -F'\t' '{print "❌ T.3 VIOLATION（无锁 CheckedContinuation / Task.yield() 脆测反模式）：" $1 " 行 " $2 " — " $3}'
  FAIL=1
fi

# ── T.4: 测试固定 sleep 门闩拦截（#2445 INV-3）────────────
echo "==> T.4: test code must not add fixed sleep synchronization"
T4_HITS="$(new_tmp)"
ensure_test_file_caches
{
  if [ -s "$CACHE_TEST_FILES" ]; then
    xargs -0 perl -0777 -e '
      my $root = shift;
      my %re_by_ext = (
        rs    => qr/\b(?:(?:std::)?thread::sleep|tokio::time::sleep)\s*\(/m,
        kt    => qr/\b(?:Thread\.sleep|SystemClock\.sleep|delay)\s*\(/m,
        java  => qr/\b(?:Thread\.sleep|SystemClock\.sleep|delay)\s*\(/m,
        swift => qr/\b(?:Task\.sleep|Thread\.sleep|usleep)\s*\(/m,
        js    => qr/\bsetTimeout\s*\(/m,
        mjs   => qr/\bsetTimeout\s*\(/m,
        ts    => qr/\bsetTimeout\s*\(/m,
      );
      for my $f (@ARGV) {
        next unless $f =~ /\.([a-z]+)\z/;
        my $qr = $re_by_ext{$1} or next;
        open(my $fh, "<", $f) or next;
        local $/; my $t = <$fh>; close $fh;
        $t =~ s{/\*.*?\*/}{ my $s = $&; $s =~ s/[^\n]/ /g; $s }gse;
        $t =~ s{^[ \t]*(?://|/\*|\*(?:\s|\z))[^\n]*}{}mg;
        my %seen;
        while ($t =~ /$qr/g) {
          my $ln = (substr($t, 0, $-[0]) =~ tr/\n//) + 1;
          next if $seen{$ln}++;
          (my $rel = $f) =~ s{^\Q$root\E/}{};
          print "T.4\t$rel\t$ln\n";
        }
      }
    ' "$ROOT" <"$CACHE_TEST_FILES"
  fi
  if [ -s "$CACHE_NON_TEST_RS" ]; then
    xargs -0 perl -0777 -e '
      my $root = shift;
      my $qr = qr/\b(?:(?:std::)?thread::sleep|tokio::time::sleep)\s*\(/m;
      for my $f (@ARGV) {
        open(my $fh, "<", $f) or next;
        local $/; my $orig = <$fh>; close $fh;
        next unless $orig =~ m{^[ \t]*\#\[cfg\(test\)\](?:\s*\#\[[^\]]*\])*\s*(?:pub(?:\([^)]*\))?\s+)?mod\s+\w+\s*\{}m;
        my $start = $-[0];
        my $off = (substr($orig, 0, $start) =~ tr/\n//);
        my $t = substr($orig, $start);
        $t =~ s{/\*.*?\*/}{ my $s = $&; $s =~ s/[^\n]/ /g; $s }gse;
        $t =~ s{^[ \t]*(?://|/\*|\*(?:\s|\z))[^\n]*}{}mg;
        my %seen;
        while ($t =~ /$qr/g) {
          my $ln = $off + (substr($t, 0, $-[0]) =~ tr/\n//) + 1;
          next if $seen{$ln}++;
          (my $rel = $f) =~ s{^\Q$root\E/}{};
          print "T.4\t$rel\t$ln\n";
        }
      }
    ' "$ROOT" <"$CACHE_NON_TEST_RS"
  fi
} | sort -t"$(printf '\t')" -k1,1 -k2,2 -k3,3n >"$T4_HITS"
if [ "$REPORT_ONLY" != "1" ] && [ "$ALLOW_READY" = "1" ]; then
  check_allowlist_slice '^T\.4$' "$T4_HITS" "T.4" "新增并发测试请改用确定性栅栏/通道/actor 门闩或带超时条件轮询，不要新增固定 sleep。"
fi

# ── 统一白名单报告与 ratchet 基线比对（G1/G5/T.1/T.2/T.4）──
if [ "$REPORT_ONLY" = "1" ]; then
  ALL_HITS="$(new_tmp)"
  cat "$G1_HITS" "$T1_HITS" "$T2_HITS" "$T4_HITS" | sort -t"$(printf '\t')" -k1,1 -k2,2 -k3,3n >"$ALL_HITS"
  echo "==> ARCH_REPORT_ONLY=1（G1/G5/T.1/T.2/T.4 命中汇总，不判红）"
  if [ -s "$ALL_HITS" ]; then
    awk -F'\t' '{print "   " $1 "  " $2 ":" $3}' "$ALL_HITS"
    echo "   —— 按 文件+规则 汇总（白名单草稿）——"
    awk -F'\t' '{k = $2 " | " $1; n[k]++} END {for (k in n) print "   " k " | " n[k]}' "$ALL_HITS" | sort
  else
    echo "   （无命中）"
  fi
elif [ "$ALLOW_READY" = "1" ]; then
  # ratchet：白名单相对基线分支只许降、不许升。
  # 若基线上的 tools/arch-check.sh 尚未声明某条规则（本 PR 首次引入），允许为该规则建初始存量账本；
  # 若基线没有 tools/arch-check.sh（例如最小临时测试仓），按所有规则均已启用处理（fail-closed）。
  ALLOW_REL="${ALLOWLIST#"$ROOT"/}"
  if [ "${ARCH_RATCHET_SKIP:-0}" = "1" ]; then
    echo "   ℹ️  ratchet: ARCH_RATCHET_SKIP=1，跳过基线比对"
  else
    BASE_REF="${ARCH_BASE_REF:-origin/main}"
    if BASE_TXT=$(git -C "$ROOT" show "$BASE_REF:$ALLOW_REL" 2>/dev/null); then
      BASE_N="$(new_tmp)"
      BASE_RAW="$(new_tmp)"
      GATE_OUT="$(new_tmp)"
      printf '%s\n' "$BASE_TXT" >"$BASE_RAW"
      normalize_allow "$BASE_RAW" >"$BASE_N"
      BASE_RULES="$RATCHET_RULES"
      if BASE_SCRIPT=$(git -C "$ROOT" show "$BASE_REF:tools/arch-check.sh" 2>/dev/null); then
        parsed_rules="$(printf '%s\n' "$BASE_SCRIPT" | sed -n 's/^RATCHET_RULES="\([^"]*\)"/\1/p' | head -n 1)"
        if [ -n "$parsed_rules" ]; then
          BASE_RULES="$parsed_rules"
        else
          BASE_RULES="G1 G5"
        fi
      fi
      if awk -F'\t' -v base="$BASE_REF" -v base_rules="$BASE_RULES" '
        BEGIN {
          n = split(base_rules, br, /[ \t]+/)
          for (i = 1; i <= n; i++) if (br[i] != "") known_base[br[i]] = 1
        }
        FILENAME == ARGV[1] { if ($1 != "ERR") { bs[$2 SUBSEP $3] = $1; bc[$2 SUBSEP $3] = $4 } next }
        $1 == "ERR" { next }
        {
          key = $2 SUBSEP $3
          if ($1 == "ratchet") {
            if (!($3 in known_base)) {
              init_rules[$3] = 1
              next
            }
            old = (key in bs && bs[key] == "ratchet") ? bc[key] : 0
            if ($4 + 0 > old + 0) { printf "❌ ratchet: %s | %s 计数 %d → %d（相对 %s 变大）\n", $2, $3, old, $4, base; bad = 1 }
          } else if (!(key in bs) || bs[key] != "permanent") {
            printf "❌ ratchet: 新增永久例外 %s | %s（需要 issue 拍板，不能直接加）\n", $2, $3; bad = 1
          }
        }
        END {
          for (r in init_rules) {
            printf "   ℹ️  ratchet: 规则 %s 相对 %s 首次引入，建立初始存量基线（合入后只降不升）\n", r, base
          }
          exit bad
        }' "$BASE_N" "$ALLOW_N" >"$GATE_OUT"; then
        [ -s "$GATE_OUT" ] && cat "$GATE_OUT"
        echo "   ✅ ratchet: 白名单相对 ${BASE_REF} 没有增加"
      else
        cat "$GATE_OUT"
        echo "❌ ratchet: 白名单只能缩不能增（条目、计数、永久例外都不许比 ${BASE_REF} 多）"
        FAIL=1
      fi
    elif git -C "$ROOT" rev-parse --verify -q "$BASE_REF" >/dev/null 2>&1; then
      echo "   ℹ️  ratchet: ${BASE_REF} 上还没有 ${ALLOW_REL}（本卡首次引入），跳过基线比对"
    elif [ -n "${CI:-}" ]; then
      echo "❌ ratchet: CI 里取不到基线 ${BASE_REF}——拿不到基线就无法证明「只降不升」，按失败处理"
      echo "   （push 到 main 的场景请显式设 ARCH_RATCHET_SKIP=1；PR 请先 git fetch 基线分支）"
      FAIL=1
    else
      echo "   ⚠️  ratchet: 本地没有基线 ${BASE_REF}，已跳过（CI 会比对）。git fetch origin main 后重跑可本地验证"
    fi
  fi
fi

# ── Result ──────────────────────────────────────────

if [ $FAIL -eq 0 ]; then
  echo ""
  echo "✅ arch-check: all architecture rules passed"
  exit 0
else
  echo ""
  echo "❌ arch-check: $FAIL rule(s) violated"
  exit 1
fi
