#!/usr/bin/env python3
"""Read the bundled iOS app and Share Extension metadata from the final IPA."""

import argparse
import json
from pathlib import Path
import plistlib
import re
import sys
import zipfile


RUNNER_INFO = "Payload/Runner.app/Info.plist"
EXTENSION_INFO = "Payload/Runner.app/PlugIns/Share Extension.appex/Info.plist"
RUNNER_BINARY = "Payload/Runner.app/Runner"
TRANSFER_FRAMEWORK = (
    "Payload/Runner.app/Frameworks/xdremux_transfer.framework/xdremux_transfer"
)


class PackageCheckError(ValueError):
    pass


def _read_info(package, names, path, label):
    if path not in names:
        raise PackageCheckError(f"{label}: missing {path} in the unsigned IPA")
    try:
        info = plistlib.loads(package.read(path))
    except Exception as error:
        raise PackageCheckError(f"{label}: cannot parse {path}: {error}") from error
    if not isinstance(info, dict):
        raise PackageCheckError(f"{label}: {path} is not a dictionary plist")
    return info


def _same_release_version(actual, expected):
    if actual == expected:
        return True
    # plistlib keeps the string but tolerate 15.0 vs 15.0.0 only for the
    # deployment target comparison, never for the package version/build.
    try:
        return tuple(int(part) for part in actual.split(".")) == tuple(
            int(part) for part in expected.split(".")
        )
    except (AttributeError, ValueError):
        return False


def verify_ipa(
    path,
    expected_version,
    expected_build_number,
    expected_deployment_target="15.0",
    expected_name=None,
):
    ipa = Path(path)
    if expected_name is not None and ipa.name != expected_name:
        raise PackageCheckError(
            f"iOS IPA filename mismatch: expected {expected_name}, got {ipa.name}"
        )
    if not re.fullmatch(r"\d+\.\d+\.\d+", expected_version):
        raise PackageCheckError(
            f"expected package version must have three numeric components, got {expected_version!r}"
        )
    if not re.fullmatch(r"[1-9][0-9]*", expected_build_number):
        raise PackageCheckError(
            f"expected build number must be a positive integer, got {expected_build_number!r}"
        )

    problems = []
    result = {"ipa": ipa.name, "components": {}}
    try:
        with zipfile.ZipFile(ipa) as package:
            bad_member = package.testzip()
            if bad_member is not None:
                raise PackageCheckError(f"iOS IPA CRC mismatch: {bad_member}")
            names = set(package.namelist())
            for label, member, executable in (
                ("Runner.app", RUNNER_INFO, RUNNER_BINARY),
                ("Share Extension.appex", EXTENSION_INFO, None),
            ):
                info = _read_info(package, names, member, label)
                short = info.get("CFBundleShortVersionString")
                build = info.get("CFBundleVersion")
                short_text = str(short) if short is not None else "<missing>"
                build_text = str(build) if build is not None else "<missing>"
                if short_text != expected_version:
                    problems.append(
                        f"{label}: CFBundleShortVersionString expected {expected_version}, got {short_text}"
                    )
                if build_text != expected_build_number:
                    problems.append(
                        f"{label}: CFBundleVersion expected {expected_build_number}, got {build_text}"
                    )
                minimum = info.get("MinimumOSVersion")
                minimum_text = str(minimum) if minimum is not None else "<missing>"
                if expected_deployment_target and not _same_release_version(
                    minimum_text, expected_deployment_target
                ):
                    problems.append(
                        f"{label}: MinimumOSVersion expected {expected_deployment_target}, got {minimum_text}"
                    )
                if executable is not None and executable not in names:
                    problems.append(f"{label}: missing executable {executable}")
                result["components"][label] = {
                    "CFBundleShortVersionString": short_text,
                    "CFBundleVersion": build_text,
                    "MinimumOSVersion": minimum_text,
                }
            if TRANSFER_FRAMEWORK not in names:
                problems.append(
                    f"Runner.app: missing local transfer framework binary {TRANSFER_FRAMEWORK}"
                )
    except zipfile.BadZipFile as error:
        raise PackageCheckError(f"not a valid IPA zip archive: {error}") from error

    if problems:
        raise PackageCheckError("iOS IPA verification failed:\n  - " + "\n  - ".join(problems))
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa")
    parser.add_argument("--expected-version", required=True)
    parser.add_argument("--expected-build-number", required=True)
    parser.add_argument("--expected-deployment-target", default="15.0")
    parser.add_argument("--expected-name")
    args = parser.parse_args(argv)
    try:
        result = verify_ipa(
            args.ipa,
            args.expected_version,
            args.expected_build_number,
            expected_deployment_target=args.expected_deployment_target,
            expected_name=args.expected_name,
        )
    except (PackageCheckError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    print(json.dumps(result, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
