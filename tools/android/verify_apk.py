"""Reject APKs advertising unsupported ABIs or the wrong release version."""
import argparse
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import zipfile


class ApkCheckError(ValueError):
    pass


def find_apkanalyzer():
    for variable in ("ANDROID_SDK_ROOT", "ANDROID_HOME"):
        sdk = os.environ.get(variable)
        if sdk:
            candidate = Path(sdk) / "cmdline-tools/latest/bin/apkanalyzer"
            if candidate.is_file():
                return str(candidate)
    executable = shutil.which("apkanalyzer")
    if executable:
        return executable
    raise ApkCheckError(
        "apkanalyzer was not found; set ANDROID_SDK_ROOT or put cmdline-tools on PATH"
    )


def read_apk_version(path, analyzer=None):
    """Read versionName and versionCode from the final APK's binary manifest."""
    tool = analyzer or find_apkanalyzer()
    values = {}
    for option, key in (("version-name", "version_name"), ("version-code", "version_code")):
        try:
            result = subprocess.run(
                [tool, "manifest", option, str(path)],
                check=False,
                capture_output=True,
                text=True,
                timeout=120,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            raise ApkCheckError(f"could not run apkanalyzer manifest {option}: {error}") from error
        if result.returncode != 0:
            detail = (result.stderr or result.stdout).strip()
            raise ApkCheckError(
                f"apkanalyzer manifest {option} failed with exit {result.returncode}: {detail}"
            )
        value = result.stdout.strip()
        if not value:
            raise ApkCheckError(f"apkanalyzer manifest {option} returned no value")
        values[key] = value
    return values


def verify_apk(path, expected_version=None, expected_build_number=None,
               expected_name=None, version_reader=None):
    apk_name = Path(path).name if isinstance(path, (str, os.PathLike)) else "release.apk"
    if expected_name is not None and apk_name != expected_name:
        raise ApkCheckError(
            f"APK filename mismatch: expected {expected_name}, got {apk_name}"
        )
    with zipfile.ZipFile(path) as package:
        bad_member = package.testzip()
        if bad_member is not None:
            raise ApkCheckError(f"APK CRC mismatch: {bad_member}")
        libraries = [name for name in package.namelist()
                     if name.startswith("lib/") and name.endswith(".so")]
        abis = {name.split("/")[1] for name in libraries}
        if abis != {"arm64-v8a"}:
            raise ApkCheckError(f"APK must be ARM64-only; found ABIs: {sorted(abis)}")
        required = {"libapp.so", "libflutter.so", "libxdremux_core.so",
                    "libc++_shared.so", "libxdremux_transfer.so"}
        missing = required - {name.rsplit("/", 1)[1] for name in libraries}
        if missing:
            raise ApkCheckError(f"Missing Android native payload: {sorted(missing)}")
        for name in libraries:
            with package.open(name) as library:
                header = library.read(64)
            if (len(header) < 64 or header[:6] != b"\x7fELF\x02\x01"
                    or struct.unpack_from("<H", header, 18)[0] != 183):
                raise ApkCheckError(f"Not an ARM64 ELF library: {name}")
    result = {"abis": sorted(abis),
              "elf_libraries": len(libraries), "crc": "pass"}
    if expected_version is not None or expected_build_number is not None:
        actual = (version_reader or read_apk_version)(path)
        version_name = str(actual.get("version_name", ""))
        version_code = str(actual.get("version_code", ""))
        problems = []
        if expected_version is not None and version_name != str(expected_version):
            problems.append(
                f"versionName expected {expected_version}, got {version_name or '<missing>'}"
            )
        if expected_build_number is not None and version_code != str(expected_build_number):
            problems.append(
                f"versionCode expected {expected_build_number}, got {version_code or '<missing>'}"
            )
        if problems:
            raise ApkCheckError("APK version mismatch:\n  - " + "\n  - ".join(problems))
        result.update({"version_name": version_name, "version_code": version_code})
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk")
    parser.add_argument("--expected-version")
    parser.add_argument("--expected-build-number")
    parser.add_argument("--expected-name")
    arguments = parser.parse_args()
    try:
        result = verify_apk(
            arguments.apk,
            expected_version=arguments.expected_version,
            expected_build_number=arguments.expected_build_number,
            expected_name=arguments.expected_name,
        )
        print(json.dumps({"apk": Path(arguments.apk).name, **result}, indent=2))
    except (ApkCheckError, OSError, zipfile.BadZipFile) as error:
        raise SystemExit(str(error))
