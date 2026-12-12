"""Build and run the on-device Android HDR compatibility probe.

The probe is a dependency-free instrumentation APK. For every sample it asks
the Android framework what it sees: container tracks and HDR colour keys
(MediaExtractor), the Exif item (android.media.ExifInterface) and the decoded
bitmap together with its gain map (ImageDecoder). With no device attached,
``--build-only`` still compiles and signs the APK so the tool stays healthy.
"""
import argparse
import json
import os
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent / "hdr_probe"
PACKAGE = "com.xdremux.hdrprobe"
REMOTE_DIR = "/data/local/tmp/xdremux-hdr"
TRANSFERS = {1: "Linear", 3: "SDR", 6: "PQ", 7: "HLG"}
STANDARDS = {1: "BT.709", 2: "BT.601 PAL", 4: "BT.601 NTSC", 6: "BT.2020"}
RANGES = {1: "full", 2: "limited"}


def run(command, **kwargs):
    result = subprocess.run([str(part) for part in command], capture_output=True,
                            text=True, **kwargs)
    if result.returncode != 0:
        raise SystemExit(f"Command failed: {' '.join(str(part) for part in command)}\n"
                         f"{result.stderr.strip()}")
    return result.stdout


def sdk_root(explicit=None):
    root = (explicit or os.environ.get("ANDROID_HOME")
            or os.environ.get("ANDROID_SDK_ROOT"))
    if not root:
        guess = Path.home() / "Library/Android/sdk"
        root = str(guess) if guess.is_dir() else None
    if not root or not Path(root).is_dir():
        raise SystemExit("Android SDK not found; pass --sdk or set ANDROID_HOME")
    return Path(root)


def newest(root, pattern):
    candidates = sorted(root.glob(pattern))
    if not candidates:
        raise SystemExit(f"Android SDK component missing: {root / pattern}")
    return candidates[-1]


def build(sdk, work):
    """Compile the probe against the installed platform and sign a debug APK."""
    build_tools = newest(sdk / "build-tools", "*")
    android_jar = newest(sdk / "platforms", "android-*") / "android.jar"
    classes, dex = work / "classes", work / "dex"
    classes.mkdir()
    dex.mkdir()
    sources = sorted((HERE / "src").rglob("*.java"))
    run(["javac", "--release", "8", "-classpath", android_jar, "-d", classes, *sources])
    run([build_tools / "d8", "--lib", android_jar, "--min-api", "28", "--output", dex,
         *sorted(classes.rglob("*.class"))])
    unsigned = work / "probe-unsigned.apk"
    run([build_tools / "aapt2", "link", "-o", unsigned, "--manifest",
         HERE / "AndroidManifest.xml", "-I", android_jar])
    with zipfile.ZipFile(unsigned, "a") as package:
        package.write(dex / "classes.dex", "classes.dex")
    aligned = work / "probe-aligned.apk"
    run([build_tools / "zipalign", "-f", "4", unsigned, aligned])
    default_keystore = Path.home() / ".android" / "debug.keystore"
    keystore = default_keystore if default_keystore.is_file() else work / "debug.keystore"
    if not keystore.exists():
        run(["keytool", "-genkeypair", "-keystore", keystore, "-storepass", "android",
             "-alias", "androiddebugkey", "-keypass", "android", "-keyalg", "RSA",
             "-keysize", "2048", "-validity", "10000",
             "-dname", "CN=Android Debug,O=Android,C=US"])
    signed = work / "hdr-probe.apk"
    run([build_tools / "apksigner", "sign", "--ks", keystore, "--ks-pass", "pass:android",
         "--key-pass", "pass:android", "--ks-key-alias", "androiddebugkey",
         "--out", signed, aligned])
    return signed


def adb(sdk, serial, *arguments):
    command = [sdk / "platform-tools" / "adb"]
    if serial:
        command.append("-s")
        command.append(serial)
    return run(command + list(arguments))


def parse_report(text):
    """Extract the JSON report from `am instrument` output."""
    marker = text.find("stream=")
    body = text[marker + len("stream="):] if marker >= 0 else text
    code = body.find("INSTRUMENTATION_CODE:")
    if code >= 0:
        body = body[:code]
    start = body.find("{")
    if start < 0:
        raise SystemExit("The probe returned no report:\n" + text.strip())
    return json.JSONDecoder().raw_decode(body[start:])[0]


def verdict(row):
    if "error" in row:
        return "失败"
    if "decodeError" in row:
        return "无法解码"
    present = (row.get("gainMap") or {}).get("present")
    if present is True:
        return "识别增益映射"
    if present is None:
        return "可解码，增益映射未知"
    return "可解码，无增益映射"


def colour_of(row):
    """Colour description of the first track, the one MediaExtractor lists for the main image."""
    tracks = row.get("tracks") or []
    if not tracks:
        return "无轨道"
    track = tracks[0]
    parts = []
    if "mime" in track:
        parts.append(str(track["mime"]).removeprefix("image/"))
    size = "x".join(str(track.get(key, "?")) for key in ("width", "height"))
    parts.append(size)
    transfer = TRANSFERS.get(track.get("colorTransfer"), str(track.get("colorTransfer", "-")))
    standard = STANDARDS.get(track.get("colorStandard"), str(track.get("colorStandard", "-")))
    if track.get("colorTransfer") is not None or track.get("colorStandard") is not None:
        parts.append(f"{standard}/{transfer}/{RANGES.get(track.get('colorRange'), '-')}")
    flags = [name for name, key in (("静态HDR", "hdrStaticInfo"), ("HDR10+", "hdr10PlusInfo"))
             if track.get(key)]
    return " ".join(parts + flags)


def _format_metric(value):
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return f"{value:.2f}"
    if isinstance(value, list) and value and all(
        isinstance(item, (int, float)) and not isinstance(item, bool)
        for item in value
    ):
        if max(value) - min(value) < 1e-4:
            return f"{value[0]:.2f}"
        return "/".join(f"{item:.2f}" for item in value)
    return None


def gain_text(row):
    gain = row.get("gainMap") or {}
    present = gain.get("present")
    if present is True:
        parts = [f"有 {gain.get('width')}x{gain.get('height')}"]
        full_hdr = _format_metric(gain.get("displayRatioForFullHdr"))
        if full_hdr is not None:
            parts.append(f"fullHdr {full_hdr}x")
        max_ratio = _format_metric(gain.get("ratioMax") or gain.get("maxRatio"))
        if max_ratio is not None:
            parts.append(f"上限 {max_ratio}x")
        gamma = _format_metric(gain.get("gamma"))
        if gamma is not None:
            parts.append(f"gamma {gamma}")
        return " ".join(parts)
    if present is None:
        return "系统未报告"
    return "无"


def summarize(report):
    return [{"file": row.get("file", "?"), "tracks": colour_of(row),
             "size": row.get("decoderSize", f"{row.get('bitmapWidth', '?')}x{row.get('bitmapHeight', '?')}")
             if "decodeError" not in row else "-",
             "exif": str(row.get("exifOrientation", "未读到")),
             "gain": gain_text(row), "verdict": verdict(row),
             "error": row.get("error") or row.get("decodeError", "")}
            for row in report.get("files", [])]


def render_markdown(report, rows):
    device = f"{report.get('manufacturer', '?')} {report.get('model', '?')}，Android {report.get('release', '?')}（API {report.get('sdk', '?')}）"
    lines = ["# Android HDR 兼容性探针报告", "", f"设备：{device}", "",
             "| 文件 | 主图轨道与颜色 | 解码尺寸 | Exif 方向 | 增益映射 | 判定 |",
             "| --- | --- | --- | --- | --- | --- |"]
    for row in rows:
        lines.append(f"| {row['file']} | {row['tracks']} | {row['size']} | {row['exif']} | {row['gain']} | {row['verdict']} |")
    errors = [row for row in rows if row["error"]]
    if errors:
        lines += ["", "## 失败明细", ""]
        lines += [f"- {row['file']}：{row['error']}" for row in errors]
    lines += ["", "“增益映射未知”表示系统低于 Android 14，接口不提供增益映射信息。", ""]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--sdk", help="Android SDK root (default: ANDROID_HOME)")
    parser.add_argument("--serial", help="adb serial when several devices are attached")
    parser.add_argument("--samples", nargs="*", type=Path, default=[],
                        help="images to push and probe")
    parser.add_argument("--out", type=Path, help="Markdown report path (default: stdout)")
    parser.add_argument("--json", type=Path, help="also save the raw JSON report here")
    parser.add_argument("--build-only", action="store_true",
                        help="compile and sign the probe, then stop")
    arguments = parser.parse_args()

    sdk = sdk_root(arguments.sdk)
    work = Path(tempfile.mkdtemp(prefix="xdremux-hdr-probe-"))
    apk = build(sdk, work)
    if arguments.build_only:
        print(f"Probe built and signed: {apk}")
        return
    for sample in arguments.samples:
        if not sample.is_file():
            raise SystemExit(f"Sample not found: {sample}")

    subprocess.run(
        [str(sdk / "platform-tools" / "adb"),
         *(["-s", arguments.serial] if arguments.serial else []),
         "uninstall", PACKAGE],
        capture_output=True, text=True, check=False,
    )
    adb(sdk, arguments.serial, "install", "-r", "-t", apk)
    adb(sdk, arguments.serial, "shell", "rm", "-rf", f"{REMOTE_DIR}/samples")
    adb(sdk, arguments.serial, "shell", "mkdir", "-p", f"{REMOTE_DIR}/samples")
    for sample in arguments.samples:
        adb(sdk, arguments.serial, "push", sample, f"{REMOTE_DIR}/samples/")
    adb(sdk, arguments.serial, "shell", "chmod", "755", REMOTE_DIR, f"{REMOTE_DIR}/samples")
    adb(sdk, arguments.serial, "shell", "chmod", "644", f"{REMOTE_DIR}/samples/*")
    adb(sdk, arguments.serial, "shell", "chmod", "777", REMOTE_DIR)
    output = adb(sdk, arguments.serial, "shell", "am", "instrument", "-w", "-r",
                 "-e", "samplesDir", f"{REMOTE_DIR}/samples",
                 "-e", "outFile", f"{REMOTE_DIR}/report.json",
                 f"{PACKAGE}/.HdrProbe")
    report = parse_report(output)
    if arguments.json:
        arguments.json.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    text = render_markdown(report, summarize(report))
    if arguments.out:
        arguments.out.write_text(text)
        print(f"Report written: {arguments.out}")
    else:
        print(text)


if __name__ == "__main__":
    sys.exit(main())
