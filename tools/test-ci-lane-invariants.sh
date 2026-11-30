#!/usr/bin/env bash
# #1489 / #2089：四端 PR 对称门禁与 5 条 lane 的不变量（含 ci-ios 并行结构与 ci-docs lane）。
#
# 判据（读 .github/workflows 下五条 lane 的 YAML：ci-rust / ci-desktop / ci-android / ci-ios / ci-docs，
# 以及 ci-desktop 引用的共享 action .github/actions/desktop-checks/action.yml）：
#   1. 每条 lane 的 on.push.branches 恰为 [main]（合入 main 后批量跑全量的入口）；
#   2. 每条 lane 的 concurrency.cancel-in-progress 以 `${{ github.event_name != 'push'` 开头、其后只许接 `&&` 合取项
#      或直接收尾、整式不许出现 `||`（push 上恒为 false：正在跑的不取消、排队只留最新）；字面量 true、缺了这一项都红；
#   3. #2089 四端 PR 对称门禁：这五个文件里 runs-on 含 windows 的 job，if 必须以 `${{ !cancelled() &&`
#      开头、整式不许出现 `||`、且不得再跳过 `pull_request`；test (windows)、clippy (windows)、
#      desktop (windows-latest) 三个名字写死的 job 必须都在（防删 job 后断言落空还报绿）。
#   4. #1555：Linux 桌面检查整个摘掉（产品不发 Linux 包）。ci-desktop.yml 不许再有 desktop-linux job、
#      不许再汇报 `desktop (ubuntu-latest)` 这个检查名，gate.needs 也不许再要它；共享 action 里的
#      `Install cargo-deny`、`License and bans audit (src-tauri)`、`Advisory audit (…)`、`vite build (UI)`
#      四步必须存在且**不带任何 `if:`**（跟着 desktop-windows 无条件跑——判的是 Cargo.lock / advisory DB /
#      Node 产物，与 runner 平台无关）；整个 action 不许有按 Linux 分支的步骤，`System deps (tauri v2 on Linux)`
#      不许回来。两条必需检查名（`desktop (windows-latest)`、`CI Desktop gate`）也在断言里（一个字不能改）。
#   4b. #2130：5 条 lane 的汇总 `gate` job 必须写 `if: ${{ !cancelled() }}`（不得写 `always()`），避免并发取消时把
#       `cancelled` 判成 `FAILURE` 假红；`ci-docs.yml` 隔离 `edited`/`ready_for_review` 且不再承载 `acceptance-gate`；
#       `ci-acceptance.yml` 独立承担 `acceptance gate` 必需检查并在 bot `edited` 时不取消在跑任务且不跳过（防 fail-open）。
#   5. #1556：release.yml 有 workflow 级 concurrency——tag 含 `-test.` 的 test 发布固定到
#      key `test-channel`、cancel-in-progress: false（新 run 排队等前一个跑完，不取消）；
#      stable 发布用另一个 key。两个 test tag 必须同组，test 与 stable 必须不同组。
#   6. #2019：release.yml 调本地可复用 workflow（`uses: ./.github/workflows/*.yml`）时，
#      被调方（workflow 顶层与每个子 job）申请的权限等级不得超过 caller 授予的等级
#      （none < read < write）。GitHub 在 run 启动前静态校验，越级时整次 run 直接
#      startup_failure——0 个 job、没有任何日志。反证：给 ci-docs.yml 的 acceptance-gate
#      加回 `issues: read`，或把所有子 job 都显式写 `contents: read` 再在顶层加 `issues: read`，
#      都必须判红（#2021）。
#   7. main-red.yml 在首次 runner 排队掉线时需执行 `gh run rerun <id> --failed`，
#      最小权限必须恰为 `{issues: write, actions: write, contents: read}`（actions 退回 read
#      会让自动重跑 403 失败；扩出额外写权限违背最小权限原则）。反证：actions 改回 read 必须判红。
#   8. #2049：`.github/workflows/*.yml` 中任何调用 `./.github/actions/system-codecs` 且显式指定
#      `with.packages` 的步骤，其包列表必须包含 `libde265-dev`（`decode-worker` / `media-codec`
#      链接 `-lde265` 依赖 `libde265.so` 符号链接，Ubuntu 26.04 的 `libheif-dev` 不再顺带安装它）；
#      `system-codecs/action.yml` 默认值自身也必须含 `libde265-dev`。反证：删掉 `artifacts.yml`
#      或 `system-codecs/action.yml` 中的 `libde265-dev` 都必须判红。
# YAML 1.1 把键 `on` 读成布尔 True，取触发表按 d.get('on', d.get(True)) 两头都认。
# 缺 PyYAML 一律判红（exit 1），不 SKIP。
# 反证：在临时目录里复制 workflows 与 desktop-checks action 造变异（去掉 Windows job 的 pull_request 条件 / 某条 lane 的
# cancel-in-progress 改 true / 删掉某条 lane 的 push 触发 / push.branches 改成别的分支 / 删掉一个 Windows job /
# 改掉必需检查名 / 把 desktop-linux job 加回来 / 给 cargo-deny 或 vite build 加回 `if: runner.os == 'Linux'` /
# 把 System deps 加回来 / gate.needs 加回 desktop-linux / 去掉 gate 的 if: always()），每种都必须判红；
# 原样必须判绿。
#
# 用法: tools/test-ci-lane-invariants.sh
# 退出码: 0 全过 / 1 有失败
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

fail=0
ok() { echo "  ✅ $1"; }
ko() { echo "  ❌ $1"; fail=1; }

if ! python3 -c 'import yaml' 2>/dev/null; then
  echo "  ❌ python3 缺 PyYAML，无法读 workflow YAML（不 SKIP：装上 PyYAML 再跑）"
  exit 1
fi

# check <仓库根>：有问题逐条打印到 stdout，退出码 1；全过退出 0、不打印。
check() {
  python3 - "$1" "$ROOT/tools/ci-paths.sh" "$ROOT/tools/ci/impact.py" "$ROOT" <<'PY'
import os, re, subprocess, sys, yaml

root = sys.argv[1]
wf = os.path.join(root, ".github", "workflows")
action_path = os.path.join(root, ".github", "actions", "desktop-checks", "action.yml")
codecs_action_path = os.path.join(root, ".github", "actions", "system-codecs", "action.yml")
LANES = ["ci-rust.yml", "ci-desktop.yml", "ci-android.yml", "ci-ios.yml", "ci-docs.yml"]
WIN_NAMES = {"test (windows)", "clippy (windows)", "desktop (windows-latest)"}
CANCEL_RE = re.compile(r"^\$\{\{\s*github\.event_name\s*!=\s*'push'\s*(&&[^|]*)?\}\}$", re.S)
WIN_IF_RE = re.compile(r"^\$\{\{\s*!cancelled\(\)\s*&&", re.S)
# #1556：release.yml workflow 级 concurrency.group 的形态：test → 固定 key，其余 → 另一 key。
RELEASE_GROUP_RE = re.compile(
    r"^\$\{\{\s*contains\(inputs\.tag,\s*'-test\.'\)\s*&&\s*'([^']+)'\s*\|\|\s*"
    r"format\('([^']*)\{0\}',\s*inputs\.tag\)\s*\}\}$",
    re.S,
)
DESKTOP_WIN_NAME = "desktop (windows-latest)"
DESKTOP_GATE_NAME = "CI Desktop gate"
GATE_NAMES = {
    "ci-rust.yml": "CI Rust gate",
    "ci-desktop.yml": "CI Desktop gate",
    "ci-android.yml": "CI Android gate",
    "ci-ios.yml": "CI iOS gate",
    "ci-docs.yml": "CI Docs gate",
}
GATE_IF_RE = re.compile(r"^\$\{\{\s*!cancelled\(\)\s*\}\}$")
# #1555：这四步原来带 `if: runner.os == 'Linux'`，现在跟着 desktop-windows 无条件跑。
PORTABLE_STEPS = {
    "Install cargo-deny",
    "License and bans audit (src-tauri)",
    "Advisory audit (src-tauri, only when its Cargo.lock / deny.toml changed)",
    "vite build (UI)",
}
bad = []
seen_win = set()

for lane in LANES:
    path = os.path.join(wf, lane)
    try:
        with open(path, encoding="utf-8") as f:
            d = yaml.safe_load(f)
    except Exception as e:  # 读不到、解析不了都判红
        bad.append(f"{lane}: 读不出 YAML（{e}）")
        continue
    if not isinstance(d, dict):
        bad.append(f"{lane}: 顶层不是映射")
        continue

    on = d.get("on", d.get(True))
    push = on.get("push") if isinstance(on, dict) else None
    branches = push.get("branches") if isinstance(push, dict) else None
    if branches != ["main"]:
        bad.append(f"{lane}: on.push.branches 应为 [main]，实为 {branches!r}")

    conc = d.get("concurrency")
    cip = conc.get("cancel-in-progress") if isinstance(conc, dict) else None
    if not isinstance(cip, str) or not CANCEL_RE.match(cip.strip()):
        bad.append(f"{lane}: concurrency.cancel-in-progress 应以 github.event_name != 'push' 为顶层合取项（push 上为 false），实为 {cip!r}")

    jobs = d.get("jobs") or {}
    for key, job in jobs.items():
        if not isinstance(job, dict):
            continue
        runs_on = job.get("runs-on")
        if "windows" not in str(runs_on).lower():
            continue
        name = job.get("name", key)
        seen_win.add(name)
        cond = job.get("if")
        if (
            not isinstance(cond, str)
            or not WIN_IF_RE.match(cond.strip())
            or "||" in cond
            or "pull_request" in cond
        ):
            bad.append(f"{lane}: Windows job「{name}」必须满足四端 PR 对称门禁（!cancelled() && 开头、无 ||、不得跳过 pull_request），实为 {cond!r}")

    if lane == "ci-docs.yml":
        pr_on = on.get("pull_request") if isinstance(on, dict) else None
        pr_types = pr_on.get("types") if isinstance(pr_on, dict) else None
        if isinstance(pr_types, list) and any(t in pr_types for t in ("edited", "ready_for_review")):
            bad.append(
                f"ci-docs.yml: on.pull_request.types 不得包含 edited / ready_for_review（避免正文编辑取消文件门禁），实为 {pr_types!r}"
            )
        if "acceptance-gate" in jobs:
            bad.append("ci-docs.yml: acceptance-gate 必须拆出至独立 ci-acceptance.yml，不得与 edited 共享并发组")
        steps = jobs.get("changes", {}).get("steps", [])
        c_with = next((step.get("with", {}) for step in steps if step.get("id") == "c"), {})
        c_lane = c_with.get("lane", "")
        if c_lane:
            if c_lane != "docs":
                bad.append(f"ci-docs.yml: changes step c lane 应为 docs，实为 {c_lane!r}")
            elif os.path.realpath(root) == os.path.realpath(sys.argv[4]):
                for name in ("AGENTS.md", "CLAUDE.md"):
                    if subprocess.run(
                        ["python3", "-B", "-I", sys.argv[3], "ci", "--repo", sys.argv[4], "--base", "-", "--lane", c_lane],
                        input=name + "\n",
                        capture_output=True, text=True, check=True,
                    ).stdout.strip() != "true":
                        bad.append(f"ci-docs.yml: only changing {name} must run the docs check")
        else:
            paths = c_with.get("paths", "")
            globs = [line.strip() for line in paths.splitlines() if line.strip() and not line.lstrip().startswith("#")]
            for name in ("AGENTS.md", "CLAUDE.md"):
                if not globs or subprocess.run(
                    ["bash", sys.argv[2], "hit", "-", *globs], input=name + "\n",
                    capture_output=True, text=True, check=True,
                ).stdout.strip() != "true":
                    bad.append(f"ci-docs.yml: only changing {name} must run the docs check")

    if lane == "ci-ios.yml":
        for req_key, req_name in (
            ("ios-static", "ios-static (lint & contract checks)"),
            ("ios", "ios (xcodegen + xcodebuild test)"),
            ("ios-packages", "ios-packages (SwiftPM)"),
            ("ios-ffi", "ios-ffi (TransportFFI + local daemon)"),
        ):
            jobj = jobs.get(req_key)
            if not isinstance(jobj, dict) or jobj.get("name") != req_name:
                bad.append(f"ci-ios.yml: 缺 {req_key} job 或 name 不是「{req_name}」")
        ios_gate = jobs.get("gate")
        if not isinstance(ios_gate, dict):
            bad.append("ci-ios.yml: 缺 gate job（CI iOS gate）")
        else:
            if ios_gate.get("name") != "CI iOS gate":
                bad.append(f"ci-ios.yml: gate 的 name 应为「CI iOS gate」，实为 {ios_gate.get('name')!r}")
            gneeds = ios_gate.get("needs")
            if not isinstance(gneeds, list) or not {"changes", "ios-static", "ios", "ios-packages", "ios-ffi"} <= set(gneeds):
                bad.append(f"ci-ios.yml: gate.needs 必须含 changes/ios-static/ios/ios-packages/ios-ffi，实为 {gneeds!r}")
        with open(path, encoding="utf-8") as rf:
            if re.search(r"^\s*target/\s*$", rf.read(), re.M):
                bad.append("ci-ios.yml: 不得缓存 1.77 GiB target/ 目录（仅缓存 ios-xcframework-* 与轻量 crates）")

    # #1555：Linux 桌面 job 必须没有；桌面检查只剩 Windows。
    if lane == "ci-desktop.yml":
        for key, job in jobs.items():
            jname = job.get("name", key) if isinstance(job, dict) else None
            if key == "desktop-linux" or jname == "desktop (ubuntu-latest)":
                bad.append(
                    f"ci-desktop.yml: 不许再有 desktop-linux job /「desktop (ubuntu-latest)」检查名"
                    f"（#1555 已永久移除 Linux 桌面检查），实为 job「{key}」name={jname!r}"
                )
        win = jobs.get("desktop-windows")
        if not isinstance(win, dict):
            bad.append(f"ci-desktop.yml: 缺 desktop-windows job（{DESKTOP_WIN_NAME} 是必需检查）")
        else:
            if win.get("name") != DESKTOP_WIN_NAME:
                bad.append(f"ci-desktop.yml: desktop-windows 的 name 应为「{DESKTOP_WIN_NAME}」，实为 {win.get('name')!r}")
            steps = win.get("steps") or []
            uses = [str(s.get("uses", "")) for s in steps if isinstance(s, dict)]
            if "./.github/actions/desktop-checks" not in uses:
                bad.append("ci-desktop.yml: desktop-windows 必须引用 ./.github/actions/desktop-checks（所有桌面步骤都在那里）")
        gate = jobs.get("gate")
        if not isinstance(gate, dict):
            bad.append(f"ci-desktop.yml: 缺 gate job（{DESKTOP_GATE_NAME} 是必需检查）")
        else:
            if gate.get("name") != DESKTOP_GATE_NAME:
                bad.append(f"ci-desktop.yml: gate 的 name 应为「{DESKTOP_GATE_NAME}」，实为 {gate.get('name')!r}")
            needs = gate.get("needs")
            if not isinstance(needs, list):
                bad.append(f"ci-desktop.yml: gate.needs 必须是列表，实为 {needs!r}")
            else:
                if "desktop-linux" in needs:
                    bad.append(f"ci-desktop.yml: gate.needs 不许再有 desktop-linux，实为 {needs!r}")
                if not {"changes", "desktop-windows"} <= set(needs):
                    bad.append(f"ci-desktop.yml: gate.needs 必须含 changes / desktop-windows，实为 {needs!r}")

    # #2130：所有 5 条 lane 的汇总 gate 必须用 ${{ !cancelled() }}，绝不能用 always()（避免并发取消判假红）。
    lane_gate = jobs.get("gate")
    if not isinstance(lane_gate, dict):
        bad.append(f"{lane}: 缺 gate job（{GATE_NAMES[lane]}）")
    else:
        if lane_gate.get("name") != GATE_NAMES[lane]:
            bad.append(f"{lane}: gate 的 name 应为「{GATE_NAMES[lane]}」，实为 {lane_gate.get('name')!r}")
        gate_if = lane_gate.get("if")
        if not isinstance(gate_if, str) or not GATE_IF_RE.match(gate_if.strip()):
            bad.append(f"{lane}: gate 的 if 必须是 ${{{{ !cancelled() }}}}（不得为 always() 或省略），实为 {gate_if!r}")

missing = WIN_NAMES - seen_win
if missing:
    bad.append("缺 Windows job：" + "、".join(sorted(missing)))

# #2130：acceptance gate 必须独立在 ci-acceptance.yml，保住必需检查名且不被 bot edited 干扰或 fail-open。
acc_path = os.path.join(wf, "ci-acceptance.yml")
try:
    with open(acc_path, encoding="utf-8") as f:
        acc = yaml.safe_load(f)
except Exception as e:
    bad.append(f"ci-acceptance.yml: 读不出 YAML（{e}）")
    acc = None
if isinstance(acc, dict):
    acc_on = acc.get("on", acc.get(True))
    acc_pr = acc_on.get("pull_request") if isinstance(acc_on, dict) else None
    if not isinstance(acc_pr, dict) or acc_pr.get("branches") != ["main"]:
        bad.append(f"ci-acceptance.yml: on.pull_request.branches 应为 [main]，实为 {acc_pr!r}")
    else:
        acc_types = acc_pr.get("types")
        req_types = {"opened", "synchronize", "reopened", "edited", "ready_for_review"}
        if not isinstance(acc_types, list) or not (req_types <= set(acc_types)):
            bad.append(f"ci-acceptance.yml: on.pull_request.types 必须包含 {sorted(req_types)}，实为 {acc_types!r}")
    if acc.get("permissions") != {"contents": "read"}:
        bad.append(f"ci-acceptance.yml: permissions 应恰为 {{'contents': 'read'}}，实为 {acc.get('permissions')!r}")
    acc_conc = acc.get("concurrency")
    acc_cip = acc_conc.get("cancel-in-progress") if isinstance(acc_conc, dict) else None
    if (
        not isinstance(acc_cip, str)
        or "github.event.action != 'edited'" not in acc_cip
        or "github.event.sender.type != 'Bot'" not in acc_cip
    ):
        bad.append(
            f"ci-acceptance.yml: concurrency.cancel-in-progress 必须避免 bot edited 取消在跑检查，实为 {acc_cip!r}"
        )
    acc_jobs = acc.get("jobs") or {}
    acc_job = acc_jobs.get("acceptance-gate")
    if not isinstance(acc_job, dict):
        bad.append("ci-acceptance.yml: 缺 acceptance-gate job")
    else:
        if acc_job.get("name") != "acceptance gate":
            bad.append(f"ci-acceptance.yml: acceptance-gate 的 name 应为「acceptance gate」，实为 {acc_job.get('name')!r}")
        acc_if = str(acc_job.get("if") or "")
        if "sender.type" in acc_if or "action != 'edited'" in acc_if:
            bad.append(
                f"ci-acceptance.yml: acceptance-gate 不得在 job 级 if 跳过 bot edited（会导致 SKIPPED 覆盖 FAILURE 的 fail-open），实为 {acc_if!r}"
            )
        steps_txt = "\n".join(str(s.get("run", "")) for s in (acc_job.get("steps") or []) if isinstance(s, dict))
        if "tools/flow/acceptance-gate.sh check" not in steps_txt:
            bad.append("ci-acceptance.yml: acceptance-gate 必须执行 tools/flow/acceptance-gate.sh check")

# #1555：共享 action 里的 Linux-only 判断与系统依赖必须没有了。
try:
    with open(action_path, encoding="utf-8") as f:
        action = yaml.safe_load(f)
except Exception as e:
    bad.append(f"desktop-checks/action.yml: 读不出 YAML（{e}）")
    action = None
if isinstance(action, dict):
    steps = ((action.get("runs") or {}).get("steps")) or []
    if not isinstance(steps, list):
        bad.append("desktop-checks/action.yml: runs.steps 不是列表")
        steps = []
    found = set()
    for step in steps:
        if not isinstance(step, dict):
            continue
        name = step.get("name")
        cond = step.get("if")
        if isinstance(name, str) and name.startswith("System deps"):
            bad.append(f"desktop-checks/action.yml:「{name}」应随 desktop-linux 一起删除，不许回来")
        if isinstance(cond, str) and "Linux" in cond:
            bad.append(f"desktop-checks/action.yml: 步骤「{name}」不该再按 Linux 分支，实为 if: {cond!r}")
        if name in PORTABLE_STEPS:
            found.add(name)
            if "if" in step:
                bad.append(
                    f"desktop-checks/action.yml: 步骤「{name}」必须无条件跑（跟 desktop-windows），不该有 if: {cond!r}"
                )
    absent = PORTABLE_STEPS - found
    if absent:
        bad.append("desktop-checks/action.yml: 缺步骤：" + "、".join(sorted(absent)))

# #1556：release.yml 的 workflow 级 concurrency：test 发布全局串行，stable 用不同 key。
try:
    with open(os.path.join(wf, "release.yml"), encoding="utf-8") as f:
        release = yaml.safe_load(f)
except Exception as e:
    bad.append(f"release.yml: 读不出 YAML（{e}）")
    release = None
if isinstance(release, dict):
    conc = release.get("concurrency")
    if not isinstance(conc, dict):
        bad.append(f"release.yml: 缺 workflow 级 concurrency（test-channel 需要全局串行），实为 {conc!r}")
    else:
        if conc.get("cancel-in-progress") is not False:
            bad.append(
                f"release.yml: concurrency.cancel-in-progress 必须为 false（排队不取消），实为 {conc.get('cancel-in-progress')!r}"
            )
        group = conc.get("group")
        m = RELEASE_GROUP_RE.match(group.strip()) if isinstance(group, str) else None
        if not m:
            bad.append(f"release.yml: concurrency.group 应把 test 发布固定到 test-channel、stable 用另一 key，实为 {group!r}")
        else:
            test_key, stable_fmt = m.group(1), m.group(2)

            def release_key(tag):
                return test_key if "-test." in tag else stable_fmt.replace("{0}", tag)

            if test_key != "test-channel":
                bad.append(f"release.yml: test 发布的 concurrency key 应为 test-channel，实为 {test_key!r}")
            if release_key("v1.2.3-test.1") != release_key("v1.2.3-test.2"):
                bad.append("release.yml: 两个不同 test tag 没有落在同一个 concurrency 组（不会串行）")
            if release_key("v1.2.3") == release_key("v1.2.3-test.1"):
                bad.append("release.yml: test 与 stable 落在同一个 concurrency 组（会互相阻塞）")

    # #2019：可复用 workflow 的权限天花板。caller job 的 permissions 决定上限（job 没写就
    # 继承 workflow 级），被调 workflow 的顶层与每个子 job 都只能等于或低于它；越级时
    # GitHub 在启动前就把整次 run 判成 startup_failure，不会留下任何 job 日志。
    LEVEL = {"none": 0, "read": 1, "write": 2}
    LEVEL_NAME = {v: k for k, v in LEVEL.items()}

    def perms_of(p):
        if p is None:
            return None
        if isinstance(p, str):
            # read-all / write-all 是每个 scope 都取该等级；其它写法按 none 处理。
            return {"*": p[:-4]} if p in ("read-all", "write-all") else {"*": "none"}
        if isinstance(p, dict):
            return {str(k): str(v) for k, v in p.items()}
        return {}

    def level_of(p, scope):
        if p is None:
            return 0
        raw = p[scope] if scope in p else p.get("*", "none")
        return LEVEL.get(raw, 0)

    for caller_key, caller_job in (release.get("jobs") or {}).items():
        uses = caller_job.get("uses") if isinstance(caller_job, dict) else None
        if not isinstance(uses, str) or not uses.startswith("./.github/workflows/"):
            continue
        callee_name = uses.rsplit("/", 1)[-1]
        try:
            with open(os.path.join(wf, callee_name), encoding="utf-8") as f:
                callee = yaml.safe_load(f)
        except Exception as e:
            bad.append(f"release.yml: job「{caller_key}」调用的 {callee_name} 读不出 YAML（{e}）")
            continue
        if not isinstance(callee, dict):
            bad.append(f"release.yml: job「{caller_key}」调用的 {callee_name} 顶层不是映射")
            continue
        caller_perms = perms_of(caller_job.get("permissions", release.get("permissions")))
        # #2021：若被调 workflow 顶层声明了 permissions，即使所有子 job 都显式覆盖了 permissions，
        # 顶层声明仍受 caller 上限约束，单独比较一次防止漏判。
        if "permissions" in callee:
            top_perms = perms_of(callee.get("permissions"))
            for scope in sorted(set(caller_perms or {}) | set(top_perms or {})):
                granted, asked = level_of(caller_perms, scope), level_of(top_perms, scope)
                if asked > granted:
                    bad.append(
                        f"release.yml: job「{caller_key}」调用 {callee_name} 的顶层 permissions "
                        f"申请 {scope}: {LEVEL_NAME[asked]}，超过 caller 授予的 {LEVEL_NAME[granted]}"
                        f"（GitHub 启动校验会判 startup_failure：删掉被调方的越级权限，不给 caller 扩权）"
                    )
        for callee_key, callee_job in (callee.get("jobs") or {}).items():
            if not isinstance(callee_job, dict):
                continue
            callee_perms = perms_of(callee_job.get("permissions", callee.get("permissions")))
            scopes = set(caller_perms or {}) | set(callee_perms or {})
            for scope in sorted(scopes):
                granted, asked = level_of(caller_perms, scope), level_of(callee_perms, scope)
                if asked > granted:
                    bad.append(
                        f"release.yml: job「{caller_key}」调用 {callee_name} 的 job「{callee_key}」"
                        f"申请 {scope}: {LEVEL_NAME[asked]}，超过 caller 授予的 {LEVEL_NAME[granted]}"
                        f"（GitHub 启动校验会判 startup_failure：删掉被调方的越级权限，不给 caller 扩权）"
                    )

# main-red.yml 最小权限锁死（自动重跑 runner 掉线需 actions: write，不得欠权也不得扩权）。
try:
    with open(os.path.join(wf, "main-red.yml"), encoding="utf-8") as f:
        main_red = yaml.safe_load(f)
except Exception as e:
    bad.append(f"main-red.yml: 读不出 YAML（{e}）")
    main_red = None
if isinstance(main_red, dict):
    mr_perms = main_red.get("permissions")
    expected_mr_perms = {"issues": "write", "actions": "write", "contents": "read"}
    if mr_perms != expected_mr_perms:
        bad.append(
            f"main-red.yml: permissions 应恰为 {expected_mr_perms!r}（gh run rerun 需 actions: write，且遵循最小权限），实为 {mr_perms!r}"
        )

# #2049：system-codecs 默认包与所有显式覆盖 with.packages 的调用点都必须包含 libde265-dev
#（decode-worker / media-codec 链接 -lde265 需要该 dev 包提供的 libde265.so）。
try:
    with open(codecs_action_path, encoding="utf-8") as f:
        codecs_action = yaml.safe_load(f)
except Exception as e:
    bad.append(f"system-codecs/action.yml: 读不出 YAML（{e}）")
    codecs_action = None
if isinstance(codecs_action, dict):
    default_pkgs = (((codecs_action.get("inputs") or {}).get("packages")) or {}).get("default", "")
    if not isinstance(default_pkgs, str) or "libde265-dev" not in default_pkgs.split():
        bad.append(
            f"system-codecs/action.yml: inputs.packages.default 必须包含 libde265-dev，实为 {default_pkgs!r}"
        )

for fname in sorted(os.listdir(wf)):
    if not fname.endswith((".yml", ".yaml")):
        continue
    fpath = os.path.join(wf, fname)
    try:
        with open(fpath, encoding="utf-8") as f:
            doc = yaml.safe_load(f)
    except Exception as e:
        bad.append(f"{fname}: 读不出 YAML（{e}）")
        continue
    if not isinstance(doc, dict):
        continue
    for jkey, job in (doc.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        for idx, step in enumerate(job.get("steps") or []):
            if not isinstance(step, dict):
                continue
            if step.get("uses") != "./.github/actions/system-codecs":
                continue
            with_cfg = step.get("with")
            if isinstance(with_cfg, dict) and "packages" in with_cfg:
                pkgs = with_cfg.get("packages")
                tokens = pkgs.split() if isinstance(pkgs, str) else []
                if "libde265-dev" not in tokens:
                    sname = step.get("name", f"step[{idx}]")
                    bad.append(
                        f"{fname}: job「{jkey}」步骤「{sname}」调用 system-codecs 显式覆盖 with.packages "
                        f"但漏带 libde265-dev（会导致链接 -lde265 失败），实为 {pkgs!r}"
                    )

for b in bad:
    print(b)
sys.exit(1 if bad else 0)
PY
}

echo "== 原样：五条 lane、桌面 action 与 release.yml 的 concurrency 不变量都成立 =="
if out="$(check "$ROOT")"; then
  ok "原样判绿"
else
  ko "原样判红："
  printf '%s\n' "$out" | sed 's/^/      /'
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# mutant <说明> <相对仓库根的路径> <sed 表达式>：复制一份 workflows + 桌面 action，
# 对一个文件做 sed 变异，必须判红。
mutant() {
  local desc="$1" file="$2" expr="$3" dir
  dir="$TMP/m$RANDOM$RANDOM"
  mkdir -p "$dir/.github/workflows" "$dir/.github/actions/desktop-checks" "$dir/.github/actions/system-codecs"
  cp "$ROOT"/.github/workflows/*.yml "$dir/.github/workflows/"
  cp "$ROOT/.github/actions/desktop-checks/action.yml" "$dir/.github/actions/desktop-checks/"
  cp "$ROOT/.github/actions/system-codecs/action.yml" "$dir/.github/actions/system-codecs/"
  sed -E "$expr" "$dir/$file" > "$dir/$file.new" && mv "$dir/$file.new" "$dir/$file"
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
mutant "test (windows) 加回 pull_request 跳过条件" .github/workflows/ci-rust.yml \
  "/name: test \\(windows\\)/,/runs-on/ s/!cancelled\\(\\) &&/!cancelled() \\&\\& github.event_name != 'pull_request' \\&\\&/"
mutant "clippy (windows) 加回 pull_request 跳过条件" .github/workflows/ci-rust.yml \
  "/name: clippy \\(windows\\)/,/runs-on/ s/!cancelled\\(\\) &&/!cancelled() \\&\\& github.event_name != 'pull_request' \\&\\&/"
mutant "desktop (windows-latest) 加回 pull_request 跳过条件" .github/workflows/ci-desktop.yml \
  "/name: desktop \\(windows-latest\\)/,/runs-on/ s/!cancelled\\(\\) &&/!cancelled() \\&\\& github.event_name != 'pull_request' \\&\\&/"
mutant "test (windows) 去掉 !cancelled()" .github/workflows/ci-rust.yml \
  "/name: test \\(windows\\)/,/runs-on/ s/!cancelled\\(\\) && //"
mutant "desktop (windows-latest) 整个 job 删掉" .github/workflows/ci-desktop.yml \
  "/^  desktop-windows:/,/^  [a-z][a-z0-9-]*:\$/{/^  desktop-windows:/d;/^  [a-z][a-z0-9-]*:\$/!d;}"
mutant "desktop (windows-latest) 改名字" .github/workflows/ci-desktop.yml \
  "s/^    name: desktop \\(windows-latest\)\$/    name: desktop (windows)/"
mutant "ci-docs changes step c 切到错误 lane (android)" .github/workflows/ci-docs.yml \
  's/^          lane: docs$/          lane: android/'
mutant "CI iOS gate 漏掉 ios-ffi" .github/workflows/ci-ios.yml \
  's/\[changes, ios-static, ios, ios-packages, ios-ffi\]/[changes, ios-static, ios, ios-packages]/'
mutant "CI iOS gate 改名字" .github/workflows/ci-ios.yml \
  's/^    name: CI iOS gate$/    name: CI iOS Gate/'
mutant "ci-ios.yml 加回 target/ 缓存" .github/workflows/ci-ios.yml \
  's|~/.cargo/git/db/|~/.cargo/git/db/\n            target/|'
mutant "ci-docs 的 cancel-in-progress 改 true" .github/workflows/ci-docs.yml \
  "s/^  cancel-in-progress: .*/  cancel-in-progress: true/"
mutant "ci-ios 的 cancel-in-progress 去掉 push 那一项" .github/workflows/ci-ios.yml \
  "s/cancel-in-progress: \\\$\\{\\{ github\\.event_name != 'push' && /cancel-in-progress: \${{ /"
mutant "ci-rust 的 cancel-in-progress 末尾接 || true" .github/workflows/ci-rust.yml \
  "s/^(  cancel-in-progress: .*) \\}\\}\$/\\1 || true }}/"
mutant "ci-android 删掉 push 触发" .github/workflows/ci-android.yml \
  "/^  push:\$/,/^    branches: \\[main\\]\$/d"
mutant "ci-rust 的 push.branches 改成 develop" .github/workflows/ci-rust.yml \
  "/^  push:\$/,/^    branches:/ s/branches: \\[main\\]/branches: [develop]/"
mutant "desktop-linux job 加回来" .github/workflows/ci-desktop.yml \
  "s/^  changes:\$/  desktop-linux:\n    name: desktop (ubuntu-latest)\n    runs-on: ubuntu-latest\n  changes:/"
mutant "Install cargo-deny 加回 runner.os == 'Linux'" .github/actions/desktop-checks/action.yml \
  "s/^(    - name: Install cargo-deny)\$/\\1\n      if: runner.os == 'Linux'/"
mutant "vite build (UI) 加回 runner.os == 'Linux'" .github/actions/desktop-checks/action.yml \
  "s/^(    - name: vite build \\(UI\\))\$/\\1\n      if: runner.os == 'Linux'/"
mutant "System deps (tauri v2 on Linux) 加回来" .github/actions/desktop-checks/action.yml \
  "s/^(    - name: Stub sidecar)\$/    - name: System deps (tauri v2 on Linux)\n      shell: bash\n      run: echo apt\n\\1/"
mutant "gate.needs 加回 desktop-linux" .github/workflows/ci-desktop.yml \
  "s/^    needs: \\[changes, desktop-windows\\]\$/    needs: [changes, desktop-linux, desktop-windows]/"
mutant "CI Desktop gate 退回 if: always()" .github/workflows/ci-desktop.yml \
  "/^  gate:/,/^    runs-on:/ s/^    if: .*$/    if: always()/"
mutant "CI Desktop gate 改为 if: false" .github/workflows/ci-desktop.yml \
  "/^  gate:/,/^    runs-on:/ s/^    if: .*$/    if: false/"
mutant "CI Rust gate 退回 if: always()" .github/workflows/ci-rust.yml \
  "/^  gate:/,/^    runs-on:/ s/^    if: .*$/    if: always()/"
mutant "CI Android gate 退回 if: always()" .github/workflows/ci-android.yml \
  "/^  gate:/,/^    runs-on:/ s/^    if: .*$/    if: always()/"
mutant "CI iOS gate 退回 if: always()" .github/workflows/ci-ios.yml \
  "/^  gate:/,/^    runs-on:/ s/^    if: .*$/    if: always()/"
mutant "CI Docs gate 退回 if: always()" .github/workflows/ci-docs.yml \
  "/^  gate:/,/^    runs-on:/ s/^    if: .*$/    if: always()/"
mutant "CI Desktop gate 改名字" .github/workflows/ci-desktop.yml \
  "s/^    name: CI Desktop gate\$/    name: CI Desktop Gate/"

mutant "ci-docs.yml 加回 edited 触发" .github/workflows/ci-docs.yml \
  "/^  pull_request:\$/,/^  workflow_call:\$/ s/^    branches: \\[main\\]\$/    branches: [main]\n    types: [opened, synchronize, reopened, edited, ready_for_review]/"
mutant "ci-docs.yml 加回 acceptance-gate job" .github/workflows/ci-docs.yml \
  "s/^  docs:\$/  acceptance-gate:\n    name: acceptance gate\n    runs-on: ubuntu-latest\n  docs:/"
mutant "ci-acceptance.yml 改掉必需检查名" .github/workflows/ci-acceptance.yml \
  "s/^    name: acceptance gate\$/    name: acceptance-gate/"
mutant "ci-acceptance.yml 去掉 edited 触发" .github/workflows/ci-acceptance.yml \
  "s/, edited,/,/"
mutant "ci-acceptance.yml 的 cancel-in-progress 改回无条件 true" .github/workflows/ci-acceptance.yml \
  "s/^  cancel-in-progress: .*/  cancel-in-progress: true/"
mutant "ci-acceptance.yml 的 acceptance-gate 在 job 级跳过 bot edited（fail-open）" .github/workflows/ci-acceptance.yml \
  "/^  acceptance-gate:\$/,/^    runs-on:\$/ s/^    if: .*\$/    if: \${{ github.event_name == 'pull_request' \&\& (github.event.action != 'edited' || github.event.sender.type != 'Bot') }}/"

mutant "release.yml 去掉 workflow 级 concurrency" .github/workflows/release.yml \
  "/^concurrency:\$/,/^jobs:\$/d"
mutant "release.yml 的 cancel-in-progress 改成 true" .github/workflows/release.yml \
  "s/^  cancel-in-progress: false\$/  cancel-in-progress: true/"
mutant "release.yml 的 test 匹配条件改成 stable" .github/workflows/release.yml \
  "s/'-test.'/'-stable.'/"
mutant "release.yml 的 stable 也并进 test-channel 组" .github/workflows/release.yml \
  "s/format\('release-stable-.*inputs\.tag\)/'test-channel'/"
mutant "ci-docs 的 docs job 加回越级的 issues: read" .github/workflows/ci-docs.yml \
  "/^  docs:\$/,/^    steps:\$/ s/^    runs-on: ubuntu-latest\$/    runs-on: ubuntu-latest\n    permissions:\n      contents: read\n      issues: read/"
mutant "main-red.yml 的 actions: write 退回 read" .github/workflows/main-red.yml \
  "s/^  actions: write\$/  actions: read/"
mutant "main-red.yml 越权新增 pull-requests: write" .github/workflows/main-red.yml \
  "s/^  contents: read\$/  contents: read\n  pull-requests: write/"
mutant "artifacts.yml linux-bin 覆盖 system-codecs packages 漏带 libde265-dev" .github/workflows/artifacts.yml \
  "s/packages: libheif-dev libheif-plugin-libde265 libde265-dev ffmpeg/packages: libheif-dev libheif-plugin-libde265 ffmpeg/"
mutant "system-codecs/action.yml 默认 packages 漏带 libde265-dev" .github/actions/system-codecs/action.yml \
  "s/ libde265-dev//"

# #2021：构造「被调 workflow 顶层越级（加 issues: read）+ 所有子 job 均显式写 contents: read」，
# 覆盖「没有任何子 job 继承顶层 permissions 时，顶层越级仍必须被抓到」。
mutant_callee_top_perm() {
  local desc="$1" dir
  dir="$TMP/m$RANDOM$RANDOM"
  mkdir -p "$dir/.github/workflows" "$dir/.github/actions/desktop-checks" "$dir/.github/actions/system-codecs"
  cp "$ROOT"/.github/workflows/*.yml "$dir/.github/workflows/"
  cp "$ROOT/.github/actions/desktop-checks/action.yml" "$dir/.github/actions/desktop-checks/"
  cp "$ROOT/.github/actions/system-codecs/action.yml" "$dir/.github/actions/system-codecs/"
  python3 - "$dir/.github/workflows/ci-docs.yml" <<'PY'
import sys, yaml

path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    d = yaml.safe_load(f)
d["permissions"] = {"contents": "read", "issues": "read"}
for job in (d.get("jobs") or {}).values():
    if isinstance(job, dict):
        job["permissions"] = {"contents": "read"}
with open(path, "w", encoding="utf-8") as f:
    yaml.safe_dump(d, f, allow_unicode=True, sort_keys=False)
PY
  if cmp -s "$dir/.github/workflows/ci-docs.yml" "$ROOT/.github/workflows/ci-docs.yml"; then
    ko "变异没生效：${desc}"
    return
  fi
  if out="$(check "$dir")"; then
    ko "变异未判红：${desc}"
  else
    ok "变异判红：${desc} → $(printf '%s' "$out" | head -1)"
  fi
}
mutant_callee_top_perm "ci-docs 所有子 job 显式 contents: read 且顶层加越级的 issues: read"

if [ "$fail" -eq 0 ]; then
  echo "== ci-lane-invariants: green ✅ =="
else
  echo "== ci-lane-invariants: RED ❌ =="
fi
exit "$fail"
