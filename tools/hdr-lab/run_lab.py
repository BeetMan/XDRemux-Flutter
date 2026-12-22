#!/usr/bin/env python3
"""跨系统 HDR 回归实验室。

批量转换后回读产物，结合 macOS、Android 和 FFmpeg 的结果生成兼容矩阵。
样本路径来自 manifest，产物写到 manifest 的 outputRoot。
"""
import argparse
import json
import os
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


def log(message):
    print(f"[hdr-lab] {message}", flush=True)


def run(command, **kwargs):
    return subprocess.run([str(part) for part in command], capture_output=True, encoding="utf-8", **kwargs)


def load_manifest(path):
    manifest = json.loads(Path(path).read_text(encoding="utf-8"))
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
    return {entry["path"]: entry for entry in report["files"]}


def extension_for(config):
    return ".jpg" if config.get("outputContainer") in ("jpeg", "jpg") else ".heic"


def android_gainmap_expected(config):
    # Match PipelineConfig defaults and OppoCompat::wants_oppo_compat.
    return extension_for(config) == ".jpg" or (
        config.get("outputMode", "oppo") == "oppo" and config.get("oppoCompatibility", "on") != "off"
    )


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
            output = out_dir / sample["id"] / f"{source.stem}_{recipe_name}{extension_for(config)}"
            jobs.append({"id": f"{sample['id']}::{recipe_name}", "kind": "convert",
                         "input": str(source), "output": str(output), "config": config})
            records.append({"id": f"{sample['id']}::{recipe_name}", "role": "output", "sample": sample["id"],
                            "category": category, "recipe": recipe_name, "source": str(source),
                            "path": str(output), "expectFailure": bool(sample.get("expectFailure")),
                            "expectError": sample.get("expectError"),
                            "androidGainMap": android_gainmap_expected(config)})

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
            still_out = out_dir / pair["id"] / f"{still.stem}_{recipe_name}{extension_for(config)}"
            jobs.append({"id": f"{pair['id']}::{recipe_name}::still", "kind": "convert",
                         "input": str(still), "output": str(still_out), "config": config})
            records.append({"id": f"{pair['id']}::{recipe_name}::still", "role": "output", "sample": pair["id"],
                            "category": category, "recipe": recipe_name, "source": str(still),
                            "path": str(still_out), "expectFailure": False,
                            "androidGainMap": android_gainmap_expected(config)})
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
                                "motionTarget": target, "androidGainMap": True})
        if pair.get("pvt") and still_recipes:
            recipe_name = still_recipes[0]
            config = recipes[recipe_name]
            pvt_still = out_dir / pair["id"] / f"{still.stem}_pvt{extension_for(config)}"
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
                            "source": str(still), "path": str(inner), "expectFailure": False,
                            "androidGainMap": android_gainmap_expected(config)})
    return jobs, records


def run_rust(jobs, work_dir):
    jobs_path = work_dir / "jobs.json"
    results_path = work_dir / "rust-results.json"
    jobs_path.write_text(json.dumps({"jobs": jobs}, ensure_ascii=False, indent=1), encoding="utf-8")
    started = time.time()
    result = run(["cargo", "run", "--locked", "--release", "-p", "xdremux-core",
                  "--example", "hdr_lab", "--", jobs_path, results_path], cwd=REPO)
    print(result.stdout, end="", flush=True)
    if result.returncode != 0:
        raise SystemExit("hdr_lab driver failed:\n" + result.stderr[-4000:])
    log(f"Rust stage finished in {time.time() - started:.1f}s")
    return {entry["id"]: entry for entry in json.loads(results_path.read_text(encoding="utf-8"))["results"]}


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
    command = [sys.executable, "-X", "utf8", HERE / "android_stage.py",
               "--samples", *[str(p) for p in paths], "--json", json_path, "--out", md_path]
    if skip_install:
        command.append("--skip-install")
    result = run(command)
    if result.returncode != 0:
        log("Android probe failed:\n" + (result.stderr or result.stdout)[-4000:])
        return None
    report = json.loads(json_path.read_text(encoding="utf-8"))
    return index_android_entries(report), report


def pixel_stage(samples, work_dir, exif_variants):
    report_path = work_dir / "hdr-pixels.md"
    environment = dict(os.environ)
    environment["XDREMUX_HDR_PIXEL_SAMPLES_JSON"] = json.dumps([str(p) for p in samples])
    environment["XDREMUX_HDR_PIXEL_REPORT"] = str(report_path)
    environment["XDREMUX_HDR_PIXEL_EXIF_VARIANTS"] = "1" if exif_variants else "0"
    log("running the P0-1 pixel stage (cargo test --test hdr_pixels -- --ignored)")
    result = run(["cargo", "test", "--locked", "--release", "-p", "xdremux-core", "--test", "hdr_pixels", "--", "--ignored",
                  "--nocapture"], cwd=REPO, env=environment)
    tail = "\n".join(line for line in result.stdout.splitlines()
                     if line.startswith("==") or "组比较" in line or line.strip().startswith(("ok", "FAIL", "ERROR")))
    print(tail or result.stderr[-2000:], flush=True)
    return result.returncode == 0, report_path if report_path.exists() else None


def timed(name, function, *arguments, **keywords):
    """跑一个阶段并记录墙钟耗时，供报告的耗时小节使用。"""
    started = time.time()
    try:
        return name, function(*arguments, **keywords), time.time() - started
    except (SystemExit, OSError, ValueError) as error:
        log(f"{name} stage aborted: {error}")
        return name, None, time.time() - started


def effective_transform(readback):
    """按 ipma 顺序折算为水平镜像和逆时针旋转，无容器变换时才读 Exif。"""
    chain = readback.get("containerTransforms")
    if not chain:
        axis, turns = EXIF_TO_CONTAINER.get(readback.get("exifOrientation"), (None, 0))
        return (1, 2) if axis == 0 else (axis, turns)
    mirrored, turns = False, 0
    for kind, value in chain:
        if kind == "irot":
            turns += value
        else:
            mirrored = not mirrored
            turns = (2 if value == 0 else 0) - turns
    return (1 if mirrored else None, turns % 4)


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
    if readback.get("gainMapGraphValid"):
        return "关联有效，编码声明不一致"
    if "error" in structure:
        if not (readback.get("items") or {}).get("tmap"):
            return "无 ISO tmap"
        return "结构校验未通过"
    return "—"


def verify_text(readback):
    checks = []
    if "hdrJpegValid" in (readback or {}):
        checks.append("双层 JPEG " + ("✓" if readback["hdrJpegValid"] else "✗"))
    if "bundleValid" in (readback or {}):
        checks.append("实况配对 " + ("✓" if readback["bundleValid"] else "✗"))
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


def android_problem(entry, expect_gainmap=False):
    if entry is None:
        return "Android 探针缺少结果"
    if entry.get("error"):
        return "Android 探针失败 " + str(entry["error"])[:60]
    if entry.get("decodeError"):
        return "Android 解码失败 " + str(entry["decodeError"])[:60]
    if expect_gainmap and (entry.get("gainMap") or {}).get("present") is not True:
        return "Android 未识别增益映射"
    return None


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
    if arguments.reuse_android and (not arguments.reuse or arguments.no_android):
        parser.error("--reuse-android requires --reuse and cannot be used with --no-android")
    if not manifest_path.is_file():
        parser.error(f"缺少清单 {manifest_path}，请复制 manifest.example.json 并填写路径")
    manifest = load_manifest(manifest_path)

    out_root = Path(manifest.get("outputRoot", REPO / "tmp" / "hdr-lab-out")).resolve()
    out_dir = (out_root / arguments.run_id).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    log(f"outputs → {out_dir}")

    jobs, records = build_jobs(manifest, out_dir, set(arguments.only))
    unknown = set(arguments.only) - {record["sample"] for record in records}
    if unknown:
        parser.error("未知样本 " + ", ".join(sorted(unknown)))
    if not jobs:
        raise SystemExit("manifest produced no jobs")
    results_path = out_dir / "rust-results.json"
    timings = {}
    if arguments.reuse:
        if not results_path.exists():
            raise SystemExit(f"--reuse needs {results_path}")
        saved = {job["id"]: job for job in json.loads((out_dir / "jobs.json").read_text(encoding="utf-8"))["jobs"]}
        if any(saved.get(job["id"]) != job for job in jobs):
            parser.error("清单任务有变化，请重新生成产物")
        log(f"reusing {results_path}")
        results = {entry["id"]: entry for entry in json.loads(results_path.read_text(encoding="utf-8"))["results"]}
    else:
        rust_started = time.time()
        results = run_rust(jobs, out_dir)
        timings["Rust 批处理"] = time.time() - rust_started

    paths = []
    for record in records:
        path = Path(record["path"])
        if path.is_file() and str(path) not in paths:
            paths.append(str(path))

    # 常规回归只推产物，完整模式同时探测源文件。
    output_paths = {record["path"] for record in records if record["role"] != "source"}
    probe_sources = arguments.mode == "full" or arguments.android_include_sources
    android_paths = paths if probe_sources else [p for p in paths if p in output_paths]

    source_readback = {record["sample"]: results.get(record["id"], {}).get("readback") or {}
                       for record in records if record["role"] == "source"}
    # Only HEVC stills have the HEIF items the pixel comparator reconstructs.
    pixel_samples = list(dict.fromkeys(
        record["path"] for record in records
        if record["role"] == "source" and not record.get("expectFailure")
        and any(source_readback[record["sample"]].get("items", {}).get(kind) for kind in ("hvc1", "hev1"))
    ))

    android_json = out_dir / "android-report.json"
    android, android_report = ({}, None)
    if arguments.reuse_android:
        if not android_json.is_file():
            parser.error(f"--reuse-android needs {android_json}")
        log(f"reusing {android_json}")
        android_report = json.loads(android_json.read_text(encoding="utf-8"))
        android = index_android_entries(android_report)

    stages = []
    flags = []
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

    macos, macos_system = ({}, "未运行")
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
            if value is None:
                flags.append((name, "阶段执行失败"))
            elif name == "macOS 探针":
                macos, macos_system = value
            elif name == "Android 探针":
                android, android_report = value
            elif name == "P0-1 像素":
                pixel_ok, pixel_report = value
    wall_total = time.time() - wall_started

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

    for record in records:
        if record["role"] != "output":
            continue
        result = results.get(record["id"], {})
        readback = result.get("readback") or {}
        success = bool(result.get("success"))
        source = source_readback.get(record["sample"]) or {}
        problems = []
        error = str(result.get("errorMessage")
                    or (result.get("pipeline") or {}).get("errorMessage") or "未知错误")
        source_missing = not Path(record["source"]).is_file()
        if not result:
            problems.append("无任务结果")
        elif record.get("expectFailure"):
            if source_missing:
                problems.append("负例样本缺失（未覆盖 fail-closed 检查）")
            elif success or Path(record["path"]).exists():
                problems.append("负例转换成功或输出仍然存在")
            elif record.get("expectError") and record["expectError"] not in error:
                problems.append("负例的拒绝原因不符，实际为 " + error)
        elif not success:
            problems.append("转换失败 " + error[:120])
        if success and not Path(record["path"]).is_file() and not record.get("bundle"):
            problems.append("产物缺失")

        if success and record.get("bundle") and not (
                Path(record["path"]).is_dir() and readback.get("bundleValid")):
            problems.append("实况包缺失或配对无效")
        if success and readback.get("error"):
            problems.append("回读失败：" + readback["error"])
        source_size, output_size = display_size(source), display_size(readback)
        if source_size and output_size and source_size != output_size:
            problems.append(f"显示尺寸漂移 {source_size[0]}×{source_size[1]} → {output_size[0]}×{output_size[1]}")
        source_transform, output_transform = effective_transform(source), effective_transform(readback)
        baked = ("hdrJpegValid" in readback and output_transform == (None, 0)
                 and source_size and source_size == output_size)
        if success and source and readback and not record.get("bundle") and source_transform != output_transform and not baked:
            problems.append(f"方向漂移 {transform_text(source_transform)} → {transform_text(output_transform)}")
        if success and not record.get("bundle"):
            if Path(record["path"]).suffix.lower() == ".jpg":
                if not readback.get("hdrJpegValid"):
                    problems.append("双层 HDR JPEG 回读失败")
            elif not ((readback.get("gainMapStructure") or {}).get("valid")
                      or readback.get("gainMapGraphValid")):
                problems.append("增益图结构无效")
        if success and record.get("motionTarget") and not readback.get("motionPhotoValid"):
            problems.append("Motion Photo 回读失败")

        macos_entry = macos.get(str(Path(record["path"]).resolve()))
        core = (macos_entry or {}).get("coreImage") or {}
        probe_file = success and not record.get("bundle")
        if probe_file and macos_system != "未运行":
            if not macos_entry or macos_entry.get("error") or macos_entry.get("coreImageError"):
                problems.append("macOS 未能回读产物")
            elif core.get("contentHeadroom", 1) <= 1.0:
                problems.append("macOS 未识别为 HDR（余量 ≤ 1）")

        android_entry = android.get(record["path"])
        recipe = record.get("recipe", "")
        if probe_file and android_report is not None:
            problem = android_problem(android_entry, record["androidGainMap"])
            if problem:
                problems.append(problem)

        for problem in problems:
            flags.append((record["id"], problem))

        size_text = f"{output_size[0]}×{output_size[1]}" if output_size else "—"
        orientation = readback.get("exifOrientation")
        direction = f"Exif {orientation} → {transform_text(output_transform)}" if orientation else "—"
        status = "通过" if success and not problems else ("失败" if not success else "需复核")
        if record.get("expectFailure"):
            status = "样本缺失" if source_missing else ("违例" if problems else "按预期拒绝")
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
        readback = source_readback[record["sample"]]
        if not readback or readback.get("error"):
            flags.append((record["id"], "原片回读失败 " + str(readback.get("error", "缺少结果"))))
        macos_entry = macos.get(record["path"])
        if macos_system != "未运行" and (
                not macos_entry or macos_entry.get("error") or macos_entry.get("coreImageError")):
            flags.append((record["id"], "macOS 未能回读原片"))
        size = display_size(readback)
        details = readback.get("details") or {}
        android_entry = android.get(record["path"])
        android_cell = android_text(android_entry)
        if android_report is not None:
            if probe_sources:
                problem = android_problem(android_entry)
                if problem:
                    flags.append((record["id"], problem))
            elif android_entry is None:
                android_cell = "未探测（回归模式）"
        lines.append("| " + " | ".join([
            record["category"], Path(record["path"]).name,
            f"{size[0]}×{size[1]}" if size else "—",
            f"Exif {readback.get('exifOrientation', '—')} → {transform_text(effective_transform(readback))}",
            details.get("hdrKind") or "—", gain_text(readback),
            macos_text(macos_entry),
            android_cell,
        ]) + " |")

    lines += ["", "## 结构与系统探针异常", ""]
    if flags:
        lines += [f"- `{identifier}`：{problem}" for identifier, problem in flags]
    else:
        lines.append("- 无")
    if pixel_ok is not None:
        lines += ["", "## P0-1 像素校验", "",
                  f"- 结果：{'通过' if pixel_ok else '失败'}",
                  f"- 报告：`{pixel_report}`" if pixel_report else "- 未生成报告文件"]
        if not pixel_ok:
            lines.append("- 像素偏差与结构、系统识别分列，未通过项见像素报告。")
    lines += ["", "## 耗时", "",
              f"- 模式：`{arguments.mode}`"
              + (f"（Android 只推产物 {len(android_paths)} 个文件）" if android_report and not probe_sources else ""),
              f"- 并行：{'否' if arguments.sequential or len(stages) <= 1 else '是'}"]
    for name, seconds in timings.items():
        lines.append(f"- {name}：{seconds:.0f}s")
    lines.append(f"- 总墙钟：{wall_total:.0f}s（门槛 300s）")

    report_path = Path(arguments.out) if arguments.out else out_dir / "report.md"
    report_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    log(f"report → {report_path}")
    log(f"{len(flags)} structural or platform failure(s), pixel stage "
        + ("skipped" if pixel_ok is None else "passed" if pixel_ok else "FAILED"))
    return int(bool(flags) or pixel_ok is False)


if __name__ == "__main__":
    sys.exit(main())
