#!/usr/bin/env python3
"""跨系统 HDR 回归实验室 runner（研究分支 research/hdr-regression-lab）。

一条命令跑完：批量转换 → 结构回读 → macOS CoreImage 探针 → Android ADB 探针
→（可选）P0-1 FFmpeg 像素校验，并生成一份 Markdown 兼容矩阵报告。

    python3 tools/hdr-lab/run_lab.py --manifest tools/hdr-lab/manifest.json

样本与产物都不入 Git：样本路径来自 manifest，产物写到 manifest 的 outputRoot。
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]

# Exif 方向 → (imir 轴, irot 逆时针四分之一圈数)，与 exif.rs 的 container_transform 一致。
EXIF_TO_CONTAINER = {
    1: (None, 0), 2: (1, 0), 3: (None, 2), 4: (0, 0),
    5: (1, 1), 6: (None, 3), 7: (1, 3), 8: (None, 1),
}

# 这些配方在 Android 上本就不被系统识别为增益映射（已知平台边界），不标红。
ANDROID_GAINMAP_EXPECTED = {"oppo-heic", "hdr-jpeg-q95", "hdr-jpeg-q75", "google-jpeg"}


def log(message):
    print(f"[hdr-lab] {message}", flush=True)


def run(command, **kwargs):
    return subprocess.run([str(part) for part in command], capture_output=True, text=True, **kwargs)


def load_manifest(path):
    manifest = json.loads(Path(path).read_text())
    manifest.setdefault("recipes", {})
    manifest.setdefault("samples", [])
    manifest.setdefault("livePairs", [])
    manifest.setdefault("unavailable", [])
    return manifest


def resolve(root, relative):
    path = Path(relative)
    resolved = path if path.is_absolute() else Path(root) / path
    return resolved.resolve()


def index_android_entries(report):
    """Index Android entries by normalized full path (falling back to basename for legacy reports)."""
    indexed = {}
    for entry in (report or {}).get("files", []):
        if entry.get("path"):
            indexed[str(Path(entry["path"]).resolve())] = entry
        elif entry.get("file"):
            indexed[entry["file"]] = entry
    return indexed


def lookup_android(android_map, file_path):
    key = str(Path(file_path).resolve())
    return android_map.get(key) or android_map.get(Path(file_path).name)


def extension_for(recipe_name, config):
    return ".jpg" if config.get("outputContainer") in ("jpeg", "jpg") else ".heic"


def build_jobs(manifest, out_dir, only):
    """Return (jobs, records). Records carry the metadata the report needs."""
    media_root = manifest["mediaRoot"]
    recipes = manifest["recipes"]
    jobs, records = [], []

    def wanted(identifier):
        return not only or identifier in only

    for sample in manifest["samples"]:
        if not wanted(sample["id"]):
            continue
        source = resolve(media_root, sample["path"])
        category = sample.get("category", sample["id"])
        jobs.append({"id": f"{sample['id']}::source", "kind": "inspect", "path": str(source)})
        records.append({"id": f"{sample['id']}::source", "role": "source", "sample": sample["id"],
                        "category": category, "path": str(source),
                        "expectFailure": bool(sample.get("expectFailure"))})
        for recipe_name in sample.get("recipes", []):
            config = recipes[recipe_name]
            output = out_dir / sample["id"] / f"{source.stem}_{recipe_name}{extension_for(recipe_name, config)}"
            jobs.append({"id": f"{sample['id']}::{recipe_name}", "kind": "convert",
                         "input": str(source), "output": str(output), "config": config})
            records.append({"id": f"{sample['id']}::{recipe_name}", "role": "output", "sample": sample["id"],
                            "category": category, "recipe": recipe_name, "source": str(source),
                            "path": str(output), "expectFailure": bool(sample.get("expectFailure"))})

    for pair in manifest["livePairs"]:
        if not wanted(pair["id"]):
            continue
        still = resolve(media_root, pair["still"])
        movie = resolve(media_root, pair["movie"])
        category = pair.get("category", pair["id"])
        jobs.append({"id": f"{pair['id']}::source", "kind": "inspect", "path": str(still)})
        records.append({"id": f"{pair['id']}::source", "role": "source", "sample": pair["id"],
                        "category": category, "path": str(still)})
        still_recipes = pair.get("stillRecipes", [])
        for recipe_name in still_recipes:
            config = recipes[recipe_name]
            still_out = out_dir / pair["id"] / f"{still.stem}_{recipe_name}{extension_for(recipe_name, config)}"
            jobs.append({"id": f"{pair['id']}::{recipe_name}::still", "kind": "convert",
                         "input": str(still), "output": str(still_out), "config": config})
            records.append({"id": f"{pair['id']}::{recipe_name}::still", "role": "output", "sample": pair["id"],
                            "category": category, "recipe": recipe_name, "source": str(still),
                            "path": str(still_out), "expectFailure": False})
            for target in pair.get("motionTargets", []):
                suffix = ".heic" if target == "google-heic" else ".jpg"
                # Google Motion Photo 的输出文件名必须在扩展名前以 `MP` 结尾。
                motion_out = out_dir / pair["id"] / f"{still.stem}_{recipe_name}_MP{suffix}"
                job = {"id": f"{pair['id']}::{recipe_name}::{target}", "kind": "motion",
                       "still": str(still_out), "movie": str(movie), "output": str(motion_out),
                       "target": target}
                if "jpegQuality" in pair:
                    job["jpegQuality"] = pair["jpegQuality"]
                jobs.append(job)
                records.append({"id": f"{pair['id']}::{recipe_name}::{target}", "role": "output",
                                "sample": pair["id"], "category": category,
                                "recipe": f"{recipe_name} → {target}", "source": str(still),
                                "path": str(motion_out), "expectFailure": False,
                                "motionTarget": target})
        if pair.get("pvt") and still_recipes:
            recipe_name = still_recipes[0]
            config = recipes[recipe_name]
            pvt_still = out_dir / pair["id"] / f"{still.stem}_pvt{extension_for(recipe_name, config)}"
            jobs.append({"id": f"{pair['id']}::pvt-src", "kind": "convert",
                         "input": str(still), "output": str(pvt_still), "config": config})
            records.append({"id": f"{pair['id']}::pvt-src", "role": "intermediate", "sample": pair["id"],
                            "category": category, "recipe": f"{recipe_name}（pvt 源）",
                            "source": str(still), "path": str(pvt_still), "expectFailure": False})
            jobs.append({"id": f"{pair['id']}::pvt", "kind": "pair",
                         "still": str(pvt_still), "movie": str(movie), "bundle": True})
            bundle = pvt_still.with_suffix(".pvt")
            records.append({"id": f"{pair['id']}::pvt", "role": "output", "sample": pair["id"],
                            "category": category, "recipe": f"{recipe_name} → .pvt",
                            "source": str(still), "path": str(bundle), "expectFailure": False,
                            "bundle": True})
            inner = bundle / f"{pvt_still.stem}.heic"
            jobs.append({"id": f"{pair['id']}::pvt::still", "kind": "inspect", "path": str(inner)})
            records.append({"id": f"{pair['id']}::pvt::still", "role": "output", "sample": pair["id"],
                            "category": category, "recipe": f"{recipe_name} → .pvt（静帧）",
                            "source": str(still), "path": str(inner), "expectFailure": False})
    return jobs, records


def rust_binary():
    log("building the Rust batch driver (cargo build -p xdremux-core --bin hdr_lab)")
    result = run(["cargo", "build", "-p", "xdremux-core", "--bin", "hdr_lab"], cwd=REPO)
    if result.returncode != 0:
        raise SystemExit("cargo build failed:\n" + result.stderr[-4000:])
    target_dir = Path(os.environ.get("CARGO_TARGET_DIR", "") or (REPO / "target"))
    if not target_dir.is_absolute():
        target_dir = (REPO / target_dir).resolve()
    binary = target_dir / "debug" / "hdr_lab"
    if not binary.exists():
        meta = run(["cargo", "metadata", "--format-version", "1", "--no-deps"], cwd=REPO)
        if meta.returncode == 0:
            binary = Path(json.loads(meta.stdout)["target_directory"]) / "debug" / "hdr_lab"
    return binary


def run_rust(jobs, work_dir):
    jobs_path = work_dir / "jobs.json"
    results_path = work_dir / "rust-results.json"
    jobs_path.write_text(json.dumps({"jobs": jobs}, ensure_ascii=False, indent=1))
    started = time.time()
    result = run([rust_binary(), jobs_path, results_path], cwd=REPO)
    print(result.stdout, end="", flush=True)
    if result.returncode != 0:
        raise SystemExit("hdr_lab driver failed:\n" + result.stderr[-4000:])
    log(f"Rust stage finished in {time.time() - started:.1f}s")
    return {entry["id"]: entry for entry in json.loads(results_path.read_text())["results"]}


def macos_probe(paths, work_dir):
    binary = work_dir / "macos_probe"
    if not binary.exists():
        result = run(["swiftc", "-O", HERE / "macos_probe.swift", "-o", binary])
        if result.returncode != 0:
            raise SystemExit("swiftc failed:\n" + result.stderr[-4000:])
    result = run([binary, "--peak", *[str(p) for p in paths]])
    if result.returncode != 0:
        raise SystemExit("macos_probe failed:\n" + result.stderr[-4000:])
    payload = json.loads(result.stdout)
    return {str(Path(entry["path"]).resolve()): entry for entry in payload["results"]}, payload.get("system", "?")


def android_probe(paths, work_dir, skip_install=False):
    json_path = work_dir / "android-report.json"
    md_path = work_dir / "android-report.md"
    # 设备休眠时 `adb install` 会一直挂着；android_stage.py 会先唤醒，并且逐文件带超时，
    # 某个文件卡住也不会拖垮整批。
    command = [sys.executable, HERE / "android_stage.py",
               "--samples", *[str(p) for p in paths], "--json", json_path, "--out", md_path]
    if skip_install:
        command.append("--skip-install")
    result = run(command)
    if result.returncode != 0:
        log("Android probe failed:\n" + (result.stderr or result.stdout)[-4000:])
        return None
    report = json.loads(json_path.read_text())
    return index_android_entries(report), report


def pixel_stage(samples, work_dir, exif_variants):
    report_path = work_dir / "hdr-pixels.md"
    environment = dict(os.environ)
    environment["XDREMUX_FFMPEG"] = environment.get("XDREMUX_FFMPEG", "/opt/homebrew/bin/ffmpeg")
    environment["XDREMUX_HDR_PIXEL_SAMPLES"] = ":".join(str(p) for p in samples)
    environment["XDREMUX_HDR_PIXEL_REPORT"] = str(report_path)
    environment["XDREMUX_HDR_PIXEL_EXIF_VARIANTS"] = "1" if exif_variants else "0"
    log("running the P0-1 pixel stage (cargo test --test hdr_pixels -- --ignored)")
    result = run(["cargo", "test", "-p", "xdremux-core", "--test", "hdr_pixels", "--", "--ignored",
                  "--nocapture"], cwd=REPO, env=environment)
    tail = "\n".join(line for line in result.stdout.splitlines()
                     if line.startswith("==") or "组比较" in line or line.strip().startswith(("ok", "FAIL", "ERROR")))
    print(tail, flush=True)
    return result.returncode == 0, report_path if report_path.exists() else None


def timed(name, function, *arguments, **keywords):
    """跑一个阶段并记录墙钟耗时，供报告的耗时小节使用。"""
    started = time.time()
    try:
        return name, function(*arguments, **keywords), time.time() - started
    except SystemExit as error:  # 阶段失败不该拖垮整轮
        log(f"{name} stage aborted: {error}")
        return name, None, time.time() - started


def effective_transform(readback):
    """(imir 轴, irot 圈数)：容器变换优先，否则退回 Exif 方向。"""
    if not readback:
        return (None, 0)
    container = readback.get("containerTransform") or {}
    imir, irot = container.get("imir"), container.get("irot")
    if imir is not None or irot is not None:
        return (imir, irot or 0)
    orientation = readback.get("exifOrientation") or 1
    return EXIF_TO_CONTAINER.get(orientation, (None, 0))


def display_size(readback):
    details = (readback or {}).get("details") or {}
    width, height = details.get("width"), details.get("height")
    if not width or not height:
        return None
    _, turns = effective_transform(readback)
    return (height, width) if turns % 2 else (width, height)


def transform_text(transform):
    imir, turns = transform
    parts = []
    if imir is not None:
        parts.append(f"imir {imir}")
    parts.append(f"irot {turns}")
    return " + ".join(parts)


def gain_text(readback):
    structure = (readback or {}).get("gainMapStructure") or {}
    if structure.get("valid"):
        return f"{structure['width']}×{structure['height']} ×{structure['columns']}×{structure['rows']} {structure['channelCount']}ch"
    if "error" in structure:
        return "结构校验未通过"
    return "—"


def verify_text(readback):
    checks = []
    if "hdrJpegValid" in (readback or {}):
        checks.append("双层 JPEG " + ("✓" if readback["hdrJpegValid"] else "✗"))
    if "motionPhotoValid" in (readback or {}):
        checks.append("Motion Photo " + ("✓" if readback["motionPhotoValid"] else "✗"))
    details = (readback or {}).get("details") or {}
    if details.get("hdrKind"):
        checks.append(f"hdr {details['hdrKind']}")
    if (readback or {}).get("hasMotionTrailer"):
        checks.append("mpvd")
    return "，".join(checks) or "—"


def macos_text(entry):
    if not entry:
        return "—"
    if entry.get("error") or entry.get("coreImageError"):
        return "读取失败"
    core = entry.get("coreImage") or {}
    headroom = core.get("contentHeadroom")
    gains = []
    if (entry.get("isoGainMap") or {}).get("present"):
        gains.append("ISO")
    if (entry.get("hdrGainMap") or {}).get("present"):
        gains.append("HDR")
    peak = (core.get("edrPeak") or {}).get("peak")
    parts = [f"余量 {headroom:.2f}" if isinstance(headroom, (int, float)) else "余量 —"]
    parts.append("增益图 " + ("/".join(gains) if gains else "无"))
    if isinstance(peak, (int, float)):
        parts.append(f"峰值 {peak:.2f}")
    return "，".join(parts)


def android_text(entry):
    if entry is None:
        return "—"
    if entry.get("error") or entry.get("decodeError"):
        return "失败：" + str(entry.get("error") or entry.get("decodeError"))[:40]
    gain = entry.get("gainMap") or {}
    if gain.get("present") is True:
        ratio = gain.get("displayRatioForFullHdr")
        ratio_text = ""
        if isinstance(ratio, list) and ratio:
            ratio_text = f" {ratio[0]:.2f}×"
        elif isinstance(ratio, (int, float)):
            ratio_text = f" {ratio:.2f}×"
        return f"有 {gain.get('width')}×{gain.get('height')}{ratio_text}"
    if gain.get("present") is None:
        return "系统未报告"
    return "无"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--manifest", default=str(HERE / "manifest.json"))
    parser.add_argument("--out", help="Markdown report path (default: <outputRoot>/<run>/report.md)")
    parser.add_argument("--run-id", default=time.strftime("%Y%m%d-%H%M%S"))
    parser.add_argument("--only", nargs="*", default=[], help="restrict to these sample / pair ids")
    parser.add_argument("--mode", choices=("regression", "full"), default="regression",
                        help="regression（默认）= Android 只推产物；full = 源样本也推，耗时更长")
    parser.add_argument("--android-include-sources", action="store_true",
                        help="回归模式下也把源样本推上设备")
    parser.add_argument("--no-macos", action="store_true")
    parser.add_argument("--no-android", action="store_true")
    parser.add_argument("--android-skip-install", action="store_true",
                        help="reuse the probe APK already installed on the device")
    parser.add_argument("--reuse-android", action="store_true",
                        help="reuse <outputRoot>/<run-id>/android-report.json")
    parser.add_argument("--pixels", action="store_true",
                        help="(已默认开启) also run the P0-1 FFmpeg pixel stage")
    parser.add_argument("--no-pixels", action="store_true", help="skip the P0-1 pixel stage")
    parser.add_argument("--pixel-exif-variants", action="store_true")
    parser.add_argument("--sequential", action="store_true",
                        help="run the probe stages one after another (default: in parallel)")
    parser.add_argument("--reuse", action="store_true",
                        help="reuse <outputRoot>/<run-id>/rust-results.json and skip the Rust stage")
    arguments = parser.parse_args()
    wall_started = time.time()

    manifest_path = Path(arguments.manifest)
    if not manifest_path.exists():
        manifest_path = HERE / "manifest.example.json"
        log(f"manifest not found, falling back to {manifest_path.name}")
    manifest = load_manifest(manifest_path)

    out_root = Path(manifest.get("outputRoot", REPO / "tmp" / "hdr-lab-out")).resolve()
    out_dir = (out_root / arguments.run_id).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    log(f"outputs → {out_dir}")

    jobs, records = build_jobs(manifest, out_dir, set(arguments.only))
    if not jobs:
        raise SystemExit("manifest produced no jobs")
    results_path = out_dir / "rust-results.json"
    timings = {}
    if arguments.reuse:
        if not results_path.exists():
            raise SystemExit(f"--reuse needs {results_path}")
        log(f"reusing {results_path}")
        results = {entry["id"]: entry for entry in json.loads(results_path.read_text())["results"]}
    else:
        rust_started = time.time()
        results = run_rust(jobs, out_dir)
        timings["Rust 批处理"] = time.time() - rust_started

    paths = []
    for record in records:
        path = Path(record["path"])
        if path.is_file() and str(path) not in paths:
            paths.append(str(path))

    # 常规回归只推产物：源样本的 Android 结论上一轮已经建立，重复推送只是白等设备。
    output_paths = {record["path"] for record in records if record["role"] != "source"}
    probe_sources = arguments.mode == "full" or arguments.android_include_sources
    android_paths = paths if probe_sources else [p for p in paths if p in output_paths]

    pixel_samples = []
    for record in records:
        if record["role"] == "source" and not record.get("expectFailure") and record["path"] not in pixel_samples:
            pixel_samples.append(record["path"])

    android_json = out_dir / "android-report.json"
    android, android_report = ({}, None)
    if arguments.reuse_android and android_json.exists():
        log(f"reusing {android_json}")
        android_report = json.loads(android_json.read_text())
        android = index_android_entries(android_report)

    stages = []
    if not arguments.no_macos and paths:
        log(f"macOS probe on {len(paths)} file(s)")
        stages.append(("macOS 探针", lambda: macos_probe(paths, out_dir)))
    if not arguments.reuse_android and not arguments.no_android and android_paths:
        log(f"Android probe on {len(android_paths)} file(s)"
            + ("" if probe_sources else "（回归模式：只推产物）"))
        stages.append(("Android 探针", lambda: android_probe(android_paths, out_dir,
                                                           arguments.android_skip_install)))
    if not arguments.no_pixels and pixel_samples:
        stages.append(("P0-1 像素", lambda: pixel_stage(pixel_samples, out_dir,
                                                       arguments.pixel_exif_variants)))

    macos, macos_system = ({}, "?")
    pixel_ok, pixel_report = (None, None)
    if stages:
        if arguments.sequential or len(stages) == 1:
            outcomes = [timed(name, function) for name, function in stages]
        else:
            log(f"running {len(stages)} probe stage(s) in parallel")
            with ThreadPoolExecutor(max_workers=len(stages)) as pool:
                futures = [pool.submit(timed, name, function) for name, function in stages]
                outcomes = [future.result() for future in as_completed(futures)]
        for name, value, seconds in outcomes:
            timings[name] = seconds
            log(f"{name} finished in {seconds:.1f}s")
            if name == "macOS 探针" and value:
                macos, macos_system = value
            elif name == "Android 探针" and value:
                android, android_report = value
            elif name == "P0-1 像素" and value:
                pixel_ok, pixel_report = value
    wall_total = time.time() - wall_started

    by_id = {record["id"]: record for record in records}
    source_readback = {record["sample"]: results.get(record["id"], {}).get("readback")
                       for record in records if record["role"] == "source"}

    lines = ["# 跨系统 HDR 回归矩阵", "",
             f"- 运行：`{arguments.run_id}`，清单 `{manifest_path.name}`",
             f"- macOS：{macos_system}",
             f"- Android：{android_report.get('manufacturer', '?') + ' ' + android_report.get('model', '?') + '，Android ' + str(android_report.get('release', '?')) + '（API ' + str(android_report.get('sdk', '?')) + '）' if android_report else '未运行'}",
             f"- 产物目录：`{out_dir}`", ""]

    if manifest.get("unavailable"):
        lines += ["## 未覆盖的样本类别", ""]
        lines += [f"- **{item['category']}**：{item['reason']}" for item in manifest["unavailable"]]
        lines.append("")

    lines += ["## 产物矩阵", "",
              "| 类别 | 产物 | 配方 | 结果 | 显示尺寸 | 方向（Exif → 容器） | 增益图结构 | 回读校验 | macOS | Android |",
              "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"]

    flags = []
    for record in records:
        if record["role"] != "output":
            continue
        result = results.get(record["id"], {})
        readback = result.get("readback") or {}
        success = bool(result.get("success"))
        source = source_readback.get(record["sample"]) or {}
        problems = []

        source_missing = not Path(record["source"]).is_file()
        if record.get("expectFailure"):
            if source_missing:
                problems.append("负例样本缺失（未覆盖 fail-closed 检查）")
            elif success:
                problems.append("fail-closed 违例：损坏样本转换成功")
        elif not success:
            problems.append("转换失败：" + str(result.get("errorMessage")
                                              or (result.get("pipeline") or {}).get("errorMessage") or "未知错误")[:80])
        if success and not Path(record["path"]).is_file() and not record.get("bundle"):
            problems.append("产物缺失")

        if record.get("bundle"):
            readback = {}
        source_size, output_size = display_size(source), display_size(readback)
        if source_size and output_size and source_size != output_size:
            problems.append(f"显示尺寸漂移 {source_size[0]}×{source_size[1]} → {output_size[0]}×{output_size[1]}")
        source_transform, output_transform = effective_transform(source), effective_transform(readback)
        baked = output_transform == (None, 0) and source_size and source_size == output_size
        if source and readback and not record.get("bundle") and source_transform != output_transform and not baked:
            problems.append(f"方向漂移 {transform_text(source_transform)} → {transform_text(output_transform)}")
        if readback.get("hdrJpegValid") is False and not record.get("motionTarget"):
            problems.append("双层 HDR JPEG 回读失败")
        if readback.get("motionPhotoValid") is False:
            problems.append("Motion Photo 回读失败")

        macos_entry = macos.get(str(Path(record["path"]).resolve()))
        core = (macos_entry or {}).get("coreImage") or {}
        if macos_entry and not macos_entry.get("error") and core.get("contentHeadroom", 1) <= 1.0:
            problems.append("macOS 未识别为 HDR（余量 ≤ 1）")

        android_entry = lookup_android(android, record["path"])
        recipe = record.get("recipe", "")
        if android_report and android_entry is not None:
            if android_entry.get("error"):
                problems.append("Android 探针失败：" + str(android_entry["error"])[:60])
            elif android_entry.get("decodeError"):
                problems.append("Android 解码失败：" + str(android_entry["decodeError"])[:60])
            else:
                present = (android_entry.get("gainMap") or {}).get("present")
                if present is False and any(recipe.startswith(name) or name in recipe
                                            for name in ANDROID_GAINMAP_EXPECTED):
                    problems.append("Android 未识别增益映射")

        for problem in problems:
            flags.append((record["id"], problem))

        size_text = f"{output_size[0]}×{output_size[1]}" if output_size else "—"
        orientation = readback.get("exifOrientation")
        direction = f"Exif {orientation} → {transform_text(output_transform)}" if orientation else transform_text(output_transform)
        status = "通过" if success and not problems else ("失败" if not success else "需复核")
        if record.get("expectFailure"):
            status = "样本缺失" if source_missing else ("按预期拒绝" if not success else "违例")
        lines.append("| " + " | ".join([
            record["category"], Path(record["path"]).name, recipe, status, size_text, direction,
            gain_text(readback), verify_text(readback), macos_text(macos_entry), android_text(android_entry),
        ]) + " |")

    lines += ["", "## 源样本回读", "",
              "| 类别 | 样本 | 显示尺寸 | 方向 | HDR | 增益图结构 | macOS | Android |",
              "| --- | --- | --- | --- | --- | --- | --- | --- |"]
    for record in records:
        if record["role"] != "source":
            continue
        readback = results.get(record["id"], {}).get("readback") or {}
        size = display_size(readback)
        details = readback.get("details") or {}
        android_entry = lookup_android(android, record["path"])
        android_cell = android_text(android_entry)
        if android_entry is None and not probe_sources and not arguments.reuse_android:
            android_cell = "未探测（回归模式）"
        lines.append("| " + " | ".join([
            record["category"], Path(record["path"]).name,
            f"{size[0]}×{size[1]}" if size else "—",
            f"Exif {readback.get('exifOrientation', '—')} → {transform_text(effective_transform(readback))}",
            details.get("hdrKind", "—"), gain_text(readback),
            macos_text(macos.get(str(Path(record["path"]).resolve()))),
            android_cell,
        ]) + " |")

    lines += ["", "## 回归标记", ""]
    if flags:
        lines += [f"- `{identifier}`：{problem}" for identifier, problem in flags]
    else:
        lines.append("- 无")
    if pixel_ok is not None:
        lines += ["", "## P0-1 像素校验", "",
                  f"- 结果：{'通过' if pixel_ok else '失败'}",
                  f"- 报告：`{pixel_report}`" if pixel_report else "- 未生成报告文件"]
        if not pixel_ok:
            lines.append("- 说明：像素阶段按样本逐条判定，未通过项见像素报告；该阶段失败不影响上面的结构/系统层结论。")
    lines += ["", "## 耗时", "",
              f"- 模式：`{arguments.mode}`"
              + ("" if probe_sources else f"（Android 只推产物 {len(android_paths)} 个文件）"),
              f"- 并行：{'否' if arguments.sequential or len(stages) <= 1 else '是'}"]
    for name, seconds in timings.items():
        lines.append(f"- {name}：{seconds:.0f}s")
    lines.append(f"- 总墙钟：{wall_total:.0f}s（门槛 300s）")

    report_path = Path(arguments.out) if arguments.out else out_dir / "report.md"
    report_path.write_text("\n".join(lines) + "\n")
    log(f"report → {report_path}")
    log(f"{len(flags)} regression flag(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
