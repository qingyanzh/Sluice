#!/usr/bin/env python3
"""Review an interface change by its snapshot differences, not by re-reading every page.

    python3 -I scripts/ui/review.py              # impact list, render what it touches, list changes
    python3 -I scripts/ui/review.py --all        # render every fixture
    python3 -I scripts/ui/review.py --accept     # changes looked at and intended: new baselines + record
    python3 -I scripts/ui/review.py --waive "…"  # the diff changes nothing that is drawn: record why

Rendering uses the snapshot tests (`SnapshotBaseline`): the fixtures the change reaches, light
and dark, at the default page width and the narrow one (680, the main window's minimum), and
the empty and error states. Unchanged images are not shown at all. Each change is written as
`<name>-change.png`: the changed region before and after, at full resolution, with margin.
More than six changes also get `overview.png`, one sheet of them all at reduced size.

The record (`<git dir>/ui-review/record.json`) is what the pre-commit gate (`gate.py`) checks; it
holds each changed file's content hash, so any later edit needs another review, while staging or
committing the reviewed change in parts does not.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gate  # noqa: E402
import impact  # noqa: E402

ROOT = impact.ROOT
APP = impact.APP
NARROW = 680
TESTS = ["PageSnapshotTests", "DialogSnapshotTests", "AcceptanceSnapshotTests"]


def baseline_dir() -> Path:
    major = subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True, check=True).stdout.split(".")[0]
    return APP / f"Tests/SluiceAppTests/Snapshots/macos-{major}"


def run_tests(tests: list[str], env: dict[str, str], log: Path) -> int:
    pattern = "|".join(tests)
    with log.open("a") as out:
        return subprocess.run(["swift", "test", "--skip-build", "--filter", pattern], cwd=APP,
                              env={**os.environ, **env}, stdout=out, stderr=subprocess.STDOUT).returncode


def changes(run: Path) -> list[dict]:
    listed = run / "changes.tsv"
    if not listed.exists():
        return []
    out, seen = [], set()
    for line in listed.read_text().splitlines():
        kind, name, share, box = (line.split("\t") + ["", "", ""])[:4]
        if name in seen:
            continue
        seen.add(name)
        out.append({"kind": kind, "name": name, "share": float(share or 1), "box": box,
                    "image": str(run / f"{name}-change.png")})
    return out


def overview(run: Path, items: list[dict]) -> Path | None:
    images = [i["image"] for i in items if Path(i["image"]).exists()]
    if len(images) <= 6:
        return None
    target = run / "overview.png"
    script = Path(__file__).resolve().parent / "contact.swift"
    subprocess.run(["swift", str(script), str(target), *images], capture_output=True)
    return target if target.exists() else None


def render(args: argparse.Namespace, result: dict) -> int:
    run = gate.state_dir() / "run"
    shutil.rmtree(run, ignore_errors=True)
    run.mkdir(parents=True)
    log = run / "test.log"
    hit_tests = sorted({fx["test"] for fx in result["fixtures"]} & set(TESTS))
    tests = TESTS if args.all or result["everything"] else hit_tests
    page_filter = None if args.all or result["everything"] else ",".join(result["page_filter"])
    if not tests:
        print("没有快照渲染这次改动的视图。")
    elif not any(baseline_dir().glob("*.png")):
        # Baselines are local to one checkout (ignored by git): a fresh worktree has none, and
        # the snapshot tests then compare nothing, which used to read as "没有图像变化".
        print(f"没有基线：{baseline_dir()} 里没有快照，比不出任何变化。\n"
              "在工作树里先从主工作区复制同一系统版本的基线（apps/macos/Tests/SluiceAppTests/Snapshots/），再运行。")
        return 1
    else:
        started = time.time()
        build = subprocess.run(["swift", "build", "--build-tests"], cwd=APP, capture_output=True, text=True)
        if build.returncode != 0:
            print(build.stdout[-3000:] + build.stderr[-3000:])
            print("构建失败，没有渲染。")
            return 1
        env = {"SLUICE_REVIEW_DIR": str(run)}
        if page_filter is not None:
            env["SLUICE_SNAPSHOT_FILTER"] = page_filter or "-"
        status = run_tests(tests, env, log)
        if "PageSnapshotTests" in tests:
            status |= run_tests(["PageSnapshotTests"], {**env, "SLUICE_SNAPSHOT_WIDTH": str(NARROW)}, log)
        found = changes(run)
        if status != 0 and not found:
            print(log.read_text()[-4000:])
            print(f"快照测试失败，且不是图像差异，见 {log}")
            return 1
        print(f"渲染：{'、'.join(t.replace('SnapshotTests', '') for t in tests)}"
              f"{'（页面：' + page_filter + '）' if page_filter else ''}，{time.time() - started:.0f} 秒。")
    found = changes(run)
    pending = {"state": gate.file_states(result["files"]), "changes": found, "uncovered": result["uncovered"]}
    (gate.state_dir() / "pending.json").write_text(json.dumps(pending, ensure_ascii=False, indent=1))
    if not found:
        print("没有图像变化。")
    else:
        print(f"\n图像变化（{len(found)}）：先看浅色，深色只在颜色相关时逐张看。")
        for item in found:
            label = "新增" if item["kind"] == "new" else f"{item['share'] * 100:.2f}%"
            print(f"  - {item['name']}  {label}  {item['image']}")
        sheet = overview(run, found)
        if sheet:
            print(f"总览：{sheet}")
    if not found and not result["uncovered"]:
        write_record("reviewed", "没有图像变化", result, [])
        print("已记录：无图像变化。")
        return 0
    print("\n看过且都是预期的：review.py --accept"
          + ("（有未覆盖视图，需加 --covered-by \"怎么看过的\"）" if result["uncovered"] else ""))
    return 3


def write_record(kind: str, note: str, result: dict, accepted: list[str]) -> None:
    record = {"state": gate.file_states(result["files"]), "kind": kind, "note": note, "accepted": accepted,
              "files": result["files"], "time": time.strftime("%Y-%m-%d %H:%M:%S")}
    (gate.state_dir() / "record.json").write_text(json.dumps(record, ensure_ascii=False, indent=1))


def accept(args: argparse.Namespace, result: dict) -> int:
    try:
        pending = json.loads((gate.state_dir() / "pending.json").read_text())
    except (OSError, ValueError):
        print("还没有运行过 review.py。")
        return 1
    if not gate.covers(pending.get("state"), result["files"]):
        print("代码在检查之后又改过，重新运行 review.py。")
        return 1
    if result["uncovered"] and not args.covered_by:
        print("有快照覆盖不到的改动视图：\n" + "\n".join(f"  - {u}" for u in result["uncovered"])
              + "\n用实时截图看过后加 --covered-by \"看了什么、怎么看的\"。")
        return 1
    run, target = gate.state_dir() / "run", baseline_dir()
    target.mkdir(parents=True, exist_ok=True)
    accepted = []
    for item in pending["changes"]:
        actual = run / f"{item['name']}-actual.png"
        if actual.exists():
            shutil.copyfile(actual, target / f"{item['name']}.png")
            accepted.append(item["name"])
    write_record("reviewed", args.covered_by or "", result, accepted)
    print(f"已更新 {len(accepted)} 张基线并记录。")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--all", action="store_true", help="render every fixture")
    parser.add_argument("--accept", action="store_true", help="accept the listed changes as baselines")
    parser.add_argument("--covered-by", help="how changed views without a snapshot were looked at")
    parser.add_argument("--waive", metavar="REASON", help="the diff changes nothing drawn")
    args = parser.parse_args()
    result = impact.analyse("HEAD")
    if not result["files"]:
        print("没有界面代码改动。")
        return 0
    print(impact.report(result))
    print()
    if args.waive:
        write_record("waived", args.waive, result, [])
        print(f"已记录豁免：{args.waive}")
        return 0
    if args.accept:
        return accept(args, result)
    return render(args, result)


if __name__ == "__main__":
    sys.exit(main())
