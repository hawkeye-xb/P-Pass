#!/usr/bin/env python3
"""#2288：release.yml 发版前验证门禁（verify-* → create-draft / ios / 下游发布作业）的 fail-closed 回归与变异反证测试。

背景（run 47194592484，2026-12-03）：
  发版前验证 · iOS 内 ios-ffi / ios-packages 排队超时被平台标成 abandoned，导致 CI iOS gate 失败，
  可复用 workflow verify-ios 的结果既不是 failure 也不是 cancelled，旧黑名单表达式
  `!contains(needs.*.result, 'failure') && !contains(needs.*.result, 'cancelled')` 误判通过，
  create-draft 与 iOS (TestFlight) 照常发包。另外 run 42778561799 中 create-draft 失败时，
  未依赖 create-draft 的 iOS (TestFlight) 仍照常上传 TestFlight。

本测试直接加载真实 .github/workflows/release.yml，并用 tools/release/gha_sim.py 按 GitHub Actions
真实表达式语义对 job 级 `if:` 做真值表求值 + 结构门禁检查 + 变异反证（--self-test）：
  1. 结构与反模式：6 个 verify-* 均在位；全文件禁用 `!contains(needs.*.result, ...)` 与 `!= 'failure'`/`!= 'cancelled'`；
     create-draft 与 ios 均显式依赖 plan-builds 与全部 6 个 verify-*；
     ios 与全部上传/清单/基线/正文/收敛下游 job 均依赖 create-draft。
  2. 真值表求值（gha_sim.condition）：
     - release=true 且四端构建：全绿放行；任一 verify-* 为 failure / cancelled / abandoned / timed_out / unknown / '' / None / skipped 一律阻断；
     - release=true 且某端不构建（reuse / skip）：对应平台 verify-* 允许 skipped，但 abandoned / failure / cancelled 仍阻断；
       verify-rust / verify-docs / verify-e2e 在 release=true 下绝不允许 skipped；
     - release=false（补跑已有 tag）：6 个 verify-* 均为 skipped 且 plan-builds=success 放行，但任一非白名单值仍阻断；
     - ios（TestFlight）：即使 6 个 verify-* 全绿，只要 create-draft 为 failure / cancelled / abandoned / skipped 即阻断；
     - 全部下游发布作业（upload-* / finalize-* / cleanup-test-channel）：create-draft 未 success 一律阻断；
     - cleanup-test-channel：任一 writer 为 failure / cancelled / abandoned / unknown 一律阻断，success / skipped 放行。
  3. 变异反证（--self-test）：退回 `!contains(needs.*.result, ...)`、漏掉任一 verify-*、放宽必跑项允许 skipped、
     让 ios 或下游作业绕过 create-draft、cleanup-test-channel 退回 `!= 'failure'`，每种变异必红。

用法：python3 tools/release/test-verify-gate.py [--self-test] [release.yml]
退出码：0 全绿 / 1 失败
"""
from __future__ import annotations

import copy
import re
import sys
from pathlib import Path

import yaml

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
WORKFLOW = ROOT / ".github/workflows/release.yml"

sys.path.insert(0, str(HERE))
from gha_sim import Ctx, condition  # noqa: E402

ALWAYS_VERIFY_JOBS = ("verify-rust", "verify-docs", "verify-e2e")
PLATFORM_VERIFY_JOBS = ("verify-desktop", "verify-android", "verify-ios")
ALL_VERIFY_JOBS = ALWAYS_VERIFY_JOBS + PLATFORM_VERIFY_JOBS
DOWNSTREAM_AFTER_DRAFT = (
    "ios",
    "upload-android",
    "upload-macos",
    "upload-windows",
    "finalize-manifest",
    "finalize-manifest-windows",
    "finalize-ios",
    "cleanup-test-channel",
    "finalize-notes",
)
CLEANUP_WRITERS = (
    "upload-android",
    "finalize-manifest",
    "finalize-manifest-windows",
    "finalize-ios",
)
BAD_RESULTS = ("failure", "cancelled", "abandoned", "timed_out", "unknown", "", None)

BLACKLIST_RE = re.compile(
    r"contains\s*\(\s*needs\.\*\.result\b|"
    r"needs\.[A-Za-z0-9_-]+\.result\s*!=\s*'(?:failure|cancelled)'",
    re.I,
)


def _needs_list(job: dict) -> list[str]:
    raw = job.get("needs")
    if isinstance(raw, str):
        return [raw]
    if isinstance(raw, list):
        return [str(x) for x in raw]
    return []


def _eval_job_if(
    wf: dict,
    job_id: str,
    *,
    release: bool = True,
    platforms: str = "all",
    tag: str = "v2026.12.2",
    plan_result: str = "success",
    plan_outputs: dict[str, str] | None = None,
    needs_results: dict[str, str | None] | None = None,
    extra_outputs: dict[str, dict[str, str]] | None = None,
) -> bool:
    job = wf["jobs"][job_id]
    p_out = {
        "android": "build",
        "macos": "build",
        "windows": "build",
        "ios": "build",
        **(plan_outputs or {}),
    }
    res_map = dict(needs_results or {})
    out_map = dict(extra_outputs or {})
    needs: dict[str, dict] = {}
    for dep in _needs_list(job):
        if dep == "plan-builds":
            needs[dep] = {"result": res_map.get(dep, plan_result), "outputs": p_out}
        else:
            needs[dep] = {
                "result": res_map.get(dep, "success"),
                "outputs": out_map.get(dep, {}),
            }
    ctx = Ctx(
        github={"event_name": "workflow_dispatch", "ref": "refs/heads/main", "sha": "0" * 40},
        inputs={"tag": tag, "release": release, "platforms": platforms},
        secrets={},
        needs=needs,
    )
    ctx.job_status = "success" if all(n.get("result") == "success" for n in needs.values()) else "failure"
    return condition(job.get("if"), ctx)


def check(wf: dict) -> list[str]:
    bad: list[str] = []
    jobs = wf.get("jobs") or {}

    # 1. 结构完整性：6 个 verify-* 存在且挂在 plan-builds 下
    for vj in ALL_VERIFY_JOBS:
        j = jobs.get(vj)
        if not isinstance(j, dict):
            bad.append(f"缺少发版前验证 job：{vj}")
            continue
        if not str(j.get("uses", "")).startswith("./.github/workflows/"):
            bad.append(f"{vj} 必须以本地可复用 workflow（uses: ./.github/workflows/...）实现")
        if "plan-builds" not in _needs_list(j):
            bad.append(f"{vj} 的 needs 必须包含 plan-builds")

    # 2. 反模式门禁：全文件 job 级 if 禁止黑名单式 contains(needs.*.result, ...) 或 != 'failure'/'cancelled'
    for jid, job in jobs.items():
        if not isinstance(job, dict):
            continue
        cond = str(job.get("if") or "")
        if BLACKLIST_RE.search(cond):
            bad.append(f"{jid} 的 if 使用了黑名单表达式（必须改为显式白名单）：{cond.strip()!r}")

    # 3. 依赖图闭环：create-draft / ios 与所有下游发布作业
    for gate_job in ("create-draft", "ios"):
        if gate_job not in jobs:
            bad.append(f"缺少关键门禁 job：{gate_job}")
            continue
        deps = set(_needs_list(jobs[gate_job]))
        missing = ({"plan-builds"} | set(ALL_VERIFY_JOBS)) - deps
        if missing:
            bad.append(f"{gate_job}.needs 缺少前置依赖：{sorted(missing)}")

    for dj in DOWNSTREAM_AFTER_DRAFT:
        if dj not in jobs:
            bad.append(f"缺少下游发布 job：{dj}")
            continue
        if "create-draft" not in _needs_list(jobs[dj]):
            bad.append(f"{dj}.needs 必须包含 create-draft（禁止绕过 create-draft 抢跑）")

    if bad:
        # 结构或关键 job 缺失时不再做可能 KeyError 的求值
        if any(j not in jobs for j in ("create-draft", *DOWNSTREAM_AFTER_DRAFT)):
            return bad

    # 4. create-draft 与 ios 的严格白名单真值表（经真实 gha_sim 求值）
    for gate_job in ("create-draft", "ios"):
        all_ok = {v: "success" for v in ALL_VERIFY_JOBS}
        if gate_job == "ios":
            all_ok["create-draft"] = "success"

        # 4a. release=true 全构建全绿 ⇒ 放行
        if not _eval_job_if(wf, gate_job, release=True, needs_results=all_ok):
            bad.append(f"{gate_job}：release=true 且全部 verify-* 与前置均 success 时被误阻断")

        # 4b. release=true 全构建，任一 verify-* 为非 success（含 abandoned / cancelled / failure / skipped）⇒ 必须阻断
        for vj in ALL_VERIFY_JOBS:
            for st in (*BAD_RESULTS, "skipped"):
                r = {**all_ok, vj: st}
                if _eval_job_if(wf, gate_job, release=True, needs_results=r):
                    bad.append(f"{gate_job}：release=true 全构建时 {vj}={st!r} 未被阻断（fail-open）")

        # 4c. plan-builds 非 success ⇒ 必须阻断
        for st in (*BAD_RESULTS, "skipped"):
            if _eval_job_if(wf, gate_job, release=True, plan_result=st, needs_results=all_ok):
                bad.append(f"{gate_job}：plan-builds={st!r} 未被阻断")

        # 4d. release=false（补跑已有 tag）：6 个 verify-* 均为 skipped ⇒ 放行；任一为非白名单 ⇒ 阻断
        all_skipped = {v: "skipped" for v in ALL_VERIFY_JOBS}
        if gate_job == "ios":
            all_skipped["create-draft"] = "success"
        if not _eval_job_if(wf, gate_job, release=False, needs_results=all_skipped):
            bad.append(f"{gate_job}：release=false 补跑（verify-* 均为 skipped）时被误阻断")
        for vj in ALL_VERIFY_JOBS:
            for st in ("abandoned", "failure", "cancelled"):
                r = {**all_skipped, vj: st}
                if _eval_job_if(wf, gate_job, release=False, needs_results=r):
                    bad.append(f"{gate_job}：release=false 补跑时 {vj}={st!r} 未被阻断")

    # 4e. create-draft 在部分端不构建（reuse / skip）时：允许对应平台 verify-* skipped，但必跑三项仍不许 skipped，且 abandoned 仍阻断
    partial_cases = [
        ("desktop 均 reuse", {"macos": "reuse", "windows": "reuse"}, "verify-desktop"),
        ("android 判 reuse", {"android": "reuse"}, "verify-android"),
        ("ios 判 skip", {"ios": "skip"}, "verify-ios"),
    ]
    for label, pout, skipped_v in partial_cases:
        r_ok = {v: ("skipped" if v == skipped_v else "success") for v in ALL_VERIFY_JOBS}
        if not _eval_job_if(wf, "create-draft", release=True, plan_outputs=pout, needs_results=r_ok):
            bad.append(f"create-draft：release=true 且 {label} 时，{skipped_v}=skipped 应放行却被误阻断")
        for st in ("abandoned", "failure", "cancelled"):
            r_bad = {**r_ok, skipped_v: st}
            if _eval_job_if(wf, "create-draft", release=True, plan_outputs=pout, needs_results=r_bad):
                bad.append(f"create-draft：release=true 且 {label} 时，{skipped_v}={st!r} 未被阻断")
        for must_v in ALWAYS_VERIFY_JOBS:
            r_skip = {**r_ok, must_v: "skipped"}
            if _eval_job_if(wf, "create-draft", release=True, plan_outputs=pout, needs_results=r_skip):
                bad.append(f"create-draft：release=true 下必跑项 {must_v}=skipped 竟被放行")

    # 仅一端桌面构建时（macos=build, windows=reuse 或反之），verify-desktop 必须 success，不允许 skipped
    for pout in ({"macos": "build", "windows": "reuse"}, {"macos": "reuse", "windows": "build"}):
        r_dskip = {v: ("skipped" if v == "verify-desktop" else "success") for v in ALL_VERIFY_JOBS}
        if _eval_job_if(wf, "create-draft", release=True, plan_outputs=pout, needs_results=r_dskip):
            bad.append(f"create-draft：桌面仍有构建（{pout}）时 verify-desktop=skipped 未被阻断")

    # 5. ios（TestFlight）不能绕过 create-draft（即使全部 verify-* 全绿，create-draft 失败/跳过也必阻断）
    for st in ("failure", "cancelled", "abandoned", "skipped"):
        r = {**{v: "success" for v in ALL_VERIFY_JOBS}, "create-draft": st}
        if _eval_job_if(wf, "ios", release=True, needs_results=r):
            bad.append(f"ios (TestFlight)：create-draft={st!r} 时仍被放行（允许绕过 create-draft 抢跑）")

    # 6. 所有下游上传 / 清单 / 基线 / 正文 / 收敛 job：create-draft 未 success 一律阻断
    ios_out = {"ios": {"uploaded": "yes", "version": "0.13.1-test.2", "build": "1"}}
    for dj in DOWNSTREAM_AFTER_DRAFT:
        if dj == "ios":
            continue
        for st in ("skipped", "failure", "cancelled", "abandoned"):
            if _eval_job_if(
                wf,
                dj,
                release=True,
                tag="v0.13.1-test.2",
                needs_results={"create-draft": st},
                extra_outputs=ios_out,
            ):
                bad.append(f"{dj}：create-draft={st!r} 时仍被放行")

    # 7. cleanup-test-channel：所有 writer 必须白名单（success / skipped 放行，failure / cancelled / abandoned / unknown 阻断）
    all_w_ok = {"create-draft": "success", **{w: "success" for w in CLEANUP_WRITERS}}
    if not _eval_job_if(wf, "cleanup-test-channel", release=True, tag="v0.13.1-test.2", needs_results=all_w_ok):
        bad.append("cleanup-test-channel：全部 writer success 时被误阻断")
    all_w_skip = {"create-draft": "success", "upload-android": "skipped", "finalize-manifest": "success",
                  "finalize-manifest-windows": "skipped", "finalize-ios": "skipped"}
    if not _eval_job_if(wf, "cleanup-test-channel", release=True, tag="v0.13.1-test.2", needs_results=all_w_skip):
        bad.append("cleanup-test-channel：部分 writer skipped（按端发布）时被误阻断")
    for w in CLEANUP_WRITERS:
        for st in ("failure", "cancelled", "abandoned", "unknown"):
            r = {**all_w_ok, w: st}
            if _eval_job_if(wf, "cleanup-test-channel", release=True, tag="v0.13.1-test.2", needs_results=r):
                bad.append(f"cleanup-test-channel：writer {w}={st!r} 未被阻断")

    return bad


def self_test(wf: dict) -> int:
    fails = 0

    def expect_red(label: str, mutate, needle: str):
        nonlocal fails
        w = copy.deepcopy(wf)
        mutate(w)
        out = check(w)
        if any(needle in b for b in out):
            print(f"  ✅ 反证：{label} ⇒ 变红")
        else:
            print(f"  ❌ 反证失败：{label} 没有按预期变红（期望含 {needle!r}）\n     实际：{out}")
            fails += 1

    old_blacklist = (
        "${{ !cancelled() && needs.plan-builds.result == 'success' "
        "&& !contains(needs.*.result, 'failure') && !contains(needs.*.result, 'cancelled') }}"
    )
    expect_red(
        "create-draft 退回黑名单 !contains(needs.*.result, ...)",
        lambda w: w["jobs"]["create-draft"].__setitem__("if", old_blacklist),
        "abandoned",
    )
    expect_red(
        "ios 退回黑名单 !contains(needs.*.result, ...)",
        lambda w: w["jobs"]["ios"].__setitem__(
            "if",
            old_blacklist[:-3] + " && needs.plan-builds.outputs.ios == 'build' }}",
        ),
        "abandoned",
    )

    def ios_bypass_draft(w):
        w["jobs"]["ios"]["needs"] = [n for n in _needs_list(w["jobs"]["ios"]) if n != "create-draft"]
        w["jobs"]["ios"]["if"] = w["jobs"]["ios"]["if"].replace("needs.create-draft.result == 'success' &&", "")

    expect_red("ios (TestFlight) 移除 create-draft 依赖绕过草稿门禁", ios_bypass_draft, "create-draft")

    def drop_verify_ios(w):
        w["jobs"]["create-draft"]["if"] = re.sub(
            r"&&\s*\(needs\.verify-ios\.result[^)]*\)\)\)",
            "",
            w["jobs"]["create-draft"]["if"],
            flags=re.S,
        )
        # 确保即使上面正则因格式变化没匹配到，也显式替换为不含 verify-ios 的有效表达式
        if "verify-ios" in w["jobs"]["create-draft"]["if"]:
            w["jobs"]["create-draft"]["if"] = (
                "${{ !cancelled() && needs.plan-builds.result == 'success' && "
                "needs.verify-rust.result == 'success' && needs.verify-docs.result == 'success' && "
                "needs.verify-e2e.result == 'success' && needs.verify-desktop.result == 'success' && "
                "needs.verify-android.result == 'success' }}"
            )

    expect_red("create-draft 漏掉 verify-ios 核验", drop_verify_ios, "verify-ios")

    def relax_verify_rust_skip(w):
        w["jobs"]["create-draft"]["if"] = w["jobs"]["create-draft"]["if"].replace(
            "!inputs.release && needs.verify-rust.result == 'skipped'",
            "needs.verify-rust.result == 'skipped'",
        )

    expect_red("create-draft 放宽 verify-rust 在 release=true 下允许 skipped", relax_verify_rust_skip, "verify-rust")

    def relax_verify_ios_skip(w):
        w["jobs"]["create-draft"]["if"] = w["jobs"]["create-draft"]["if"].replace(
            "(!inputs.release || needs.plan-builds.outputs.ios != 'build')",
            "true",
        )

    expect_red("create-draft 放宽 verify-ios 在 ios=build 时仍允许 skipped", relax_verify_ios_skip, "verify-ios")

    def upload_bypass_draft(w):
        w["jobs"]["upload-android"]["if"] = "${{ !cancelled() && (needs.android.result == 'success' || needs.android-reuse.result == 'success') }}"

    expect_red("upload-android 去掉 needs.create-draft.result == 'success'", upload_bypass_draft, "upload-android")

    def finalize_ios_bypass_draft(w):
        w["jobs"]["finalize-ios"]["needs"] = ["ios"]
        w["jobs"]["finalize-ios"]["if"] = (
            "${{ !cancelled() && needs.ios.result == 'success' && "
            "needs.ios.outputs.uploaded == 'yes' && contains(needs.ios.outputs.version, '-test.') }}"
        )

    expect_red("finalize-ios 去掉 create-draft 依赖", finalize_ios_bypass_draft, "finalize-ios")

    def cleanup_blacklist(w):
        w["jobs"]["cleanup-test-channel"]["if"] = (
            "${{ !cancelled() && needs.create-draft.result == 'success' && "
            "needs.upload-android.result != 'failure' && needs.finalize-manifest.result != 'failure' && "
            "needs.finalize-manifest-windows.result != 'failure' && needs.finalize-ios.result != 'failure' }}"
        )

    expect_red("cleanup-test-channel 退回 != 'failure' 黑名单", cleanup_blacklist, "abandoned")

    return fails


def main() -> int:
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    path = Path(args[0]) if args else WORKFLOW
    wf = yaml.safe_load(path.read_text(encoding="utf-8"))
    problems = check(wf)
    for p in problems:
        print(f"  ❌ {p}")
    if problems:
        return 1
    print("  ✅ release.yml 发版前验证门禁：create-draft / ios / 全下游均为严格白名单 fail-closed")
    if "--self-test" in sys.argv and self_test(wf):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
