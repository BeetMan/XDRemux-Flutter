#!/usr/bin/env python3
"""Android 探针阶段：APK 只装一次，逐文件跑仪器测试并带超时。

`tools/android/hdr_probe.py` 每次调用都会重新编译 APK 并执行 `adb uninstall` +
`adb install`；无线 ADB 下设备休眠时安装会无限挂住，而且整批样本共用一次仪器测试，
只要有一个文件让探针卡住，整批就没有报告。本驱动改为：

1. 编译并安装一次 APK（可用 `--skip-install` 复用设备上已装的版本）；
2. 每个样本单独推送、单独 `am instrument`，每步都有超时；
3. 超时的文件记为失败并继续跑下一个，最后合并成同一份 JSON / Markdown 报告。

    python3 tools/hdr-lab/android_stage.py --samples a.heic b.jpg \
        --json android-report.json --out android-report.md
"""
import argparse
import json
import shlex
import subprocess
import sys
import tempfile
import time
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path.insert(0, str(REPO / "tools" / "android"))

import hdr_probe  # noqa: E402  复用 APK 构建、报告解析与 Markdown 渲染

REMOTE_ROOT = "/data/local/tmp/xdremux-hdr-stage"


class AdbTimeout(RuntimeError):
    pass


def adb_run(adb, arguments, timeout):
    command = [str(adb), *[str(part) for part in arguments]]
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise AdbTimeout(f"adb {' '.join(str(a) for a in arguments[:2])} timed out after {timeout}s")
    if result.returncode != 0:
        raise RuntimeError(f"adb {' '.join(str(a) for a in arguments)} failed: {result.stderr.strip()}")
    return result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--sdk", help="Android SDK root (default: ANDROID_HOME)")
    parser.add_argument("--serial", help="adb serial when several devices are attached")
    parser.add_argument("--samples", nargs="*", type=Path, default=[])
    parser.add_argument("--out", type=Path, help="Markdown report path")
    parser.add_argument("--json", type=Path, help="raw JSON report path")
    parser.add_argument("--skip-install", action="store_true",
                        help="reuse the probe already installed on the device")
    parser.add_argument("--force-install", action="store_true",
                        help="rebuild and reinstall the probe even when it is already installed")
    parser.add_argument("--install-timeout", type=int, default=300)
    parser.add_argument("--push-timeout", type=int, default=300)
    parser.add_argument("--probe-timeout", type=int, default=180,
                        help="per-file instrumentation timeout in seconds")
    arguments = parser.parse_args()

    sdk = hdr_probe.sdk_root(arguments.sdk)
    adb = sdk / "platform-tools" / "adb"
    prefix = ["-s", arguments.serial] if arguments.serial else []

    # 设备休眠时 adb install 会一直挂着，先唤醒。
    try:
        adb_run(adb, [*prefix, "shell", "input", "keyevent", "KEYCODE_WAKEUP"], 30)
    except (AdbTimeout, RuntimeError) as error:
        print(f"[android-stage] wake-up failed: {error}", file=sys.stderr)

    installed = False
    if not arguments.force_install:
        try:
            listing = adb_run(adb, [*prefix, "shell", "pm", "list", "packages", hdr_probe.PACKAGE], 60)
            installed = f"package:{hdr_probe.PACKAGE}" in listing
        except (AdbTimeout, RuntimeError):
            installed = False
    if installed:
        print(f"[android-stage] {hdr_probe.PACKAGE} already installed, reusing "
              "(pass --force-install to rebuild)", flush=True)
    elif not arguments.skip_install:
        work = Path(tempfile.mkdtemp(prefix="xdremux-hdr-stage-"))
        print("[android-stage] building the probe APK …", flush=True)
        apk = hdr_probe.build(sdk, work)
        started = time.time()
        adb_run(adb, [*prefix, "install", "-r", "-t", apk], arguments.install_timeout)
        print(f"[android-stage] installed in {time.time() - started:.0f}s", flush=True)

    # 一次性把全部样本推进暂存目录，再逐文件 `mv` 到各自目录：无线 ADB 下每次 adb
    # 往返都要 1 秒左右，逐文件 rm+mkdir+push+chmod 四次往返是整批耗时的大头。
    # 同名文件（不同目录下的同名产物）不能走暂存目录——后推的会覆盖先推的，所以这类
    # 样本仍然逐个直接推进自己的目录。
    present = [sample for sample in arguments.samples if sample.is_file()]
    name_counts = Counter(sample.name for sample in present)
    batch = [sample for sample in present if name_counts[sample.name] == 1]
    direct_names = {sample.name for sample in present if name_counts[sample.name] > 1}
    if direct_names:
        print(f"[android-stage] {len(direct_names)} duplicate file name(s) pushed individually: "
              f"{', '.join(sorted(direct_names))}", flush=True)
    stage_dir = f"{REMOTE_ROOT}/stage"
    try:
        adb_run(adb, [*prefix, "shell", f"rm -rf {REMOTE_ROOT} && mkdir -p {stage_dir}"], 120)
        if batch:
            try:
                adb_run(adb, [*prefix, "push", *batch, f"{stage_dir}/"],
                        max(arguments.push_timeout, 20 * len(batch)))
            except (AdbTimeout, RuntimeError) as error:
                print(f"[android-stage] batch push failed ({error}); falling back to per-file push",
                      file=sys.stderr)
                for sample in batch:
                    adb_run(adb, [*prefix, "push", sample, f"{stage_dir}/"], arguments.push_timeout)
        adb_run(adb, [*prefix, "shell", f"chmod -R 755 {REMOTE_ROOT}"], 120)
    except (AdbTimeout, RuntimeError) as error:
        print(f"[android-stage] staging failed: {error}", file=sys.stderr)

    files, device = [], {}
    for index, sample in enumerate(arguments.samples):
        name = sample.name
        sample_key = str(sample.resolve())
        if not sample.is_file():
            files.append({"file": name, "path": sample_key, "error": f"sample not found: {sample}"})
            continue
        remote_dir = f"{REMOTE_ROOT}/{index}"
        try:
            if name in direct_names:
                adb_run(adb, [*prefix, "shell", f"rm -rf {remote_dir} && mkdir -p {remote_dir}"], 120)
                adb_run(adb, [*prefix, "push", sample, f"{remote_dir}/"], arguments.push_timeout)
                adb_run(adb, [*prefix, "shell", f"chmod -R 755 {remote_dir}"], 120)
            else:
                src_remote = shlex.quote(f"{stage_dir}/{name}")
                adb_run(adb, [*prefix, "shell",
                              f"rm -rf {remote_dir} && mkdir -p {remote_dir} && "
                              f"mv {src_remote} {remote_dir}/ && chmod -R 755 {remote_dir}"], 120)
            started = time.time()
            output = adb_run(adb, [*prefix, "shell", "am", "instrument", "-w", "-r",
                                   "-e", "samplesDir", remote_dir,
                                   "-e", "outFile", f"{remote_dir}/report.json",
                                   f"{hdr_probe.PACKAGE}/.HdrProbe"], arguments.probe_timeout)
            report = hdr_probe.parse_report(output)
        except AdbTimeout as error:
            adb_run(adb, [*prefix, "shell", "am", "force-stop", hdr_probe.PACKAGE], 60)
            files.append({"file": name, "path": sample_key,
                          "error": f"探针超时（{arguments.probe_timeout}s）：{error}"})
            print(f"[android-stage] {name}: TIMEOUT", flush=True)
            continue
        except (RuntimeError, SystemExit) as error:
            files.append({"file": name, "path": sample_key, "error": str(error)})
            print(f"[android-stage] {name}: FAILED {error}", flush=True)
            continue

        for key in ("manufacturer", "model", "release", "sdk"):
            device.setdefault(key, report.get(key))
        entries = report.get("files", [])
        if entries:
            entry = entries[0]
            entry["file"] = name
            entry["path"] = sample_key
            files.append(entry)
            gain = (entry.get("gainMap") or {}).get("present")
            print(f"[android-stage] {name}: {'gainmap' if gain else 'no gainmap'} "
                  f"({time.time() - started:.1f}s)", flush=True)
        else:
            files.append({"file": name, "path": sample_key, "error": "探针未返回该文件的结果"})
            print(f"[android-stage] {name}: no result", flush=True)

    merged = {**device, "files": files}
    if arguments.json:
        arguments.json.write_text(json.dumps(merged, ensure_ascii=False, indent=2) + "\n")
    text = hdr_probe.render_markdown(merged, hdr_probe.summarize(merged))
    if arguments.out:
        arguments.out.write_text(text)
        print(f"[android-stage] report → {arguments.out}")
    else:
        print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
