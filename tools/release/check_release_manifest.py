#!/usr/bin/env python3
"""Check the exact seven release assets against resolve_version.py outputs."""

import argparse
import os
from pathlib import Path
import re
import sys


PACKAGE_VERSION_RE = re.compile(r"^\d+\.\d+\.\d+$")
BUILD_NUMBER_RE = re.compile(r"^[1-9][0-9]*$")
ASSET_VERSION_RE = re.compile(r"^(\d+\.\d+\.\d+)((?:-(?:pre|rc)\.\d+)?)$")
WINDOWS_CI_RE = re.compile(r"^ci-[0-9]+$")
MOBILE_CI_RE = re.compile(r"^ci-[0-9a-f]{7}$")

PLATFORM_ASSET_KEYS = (
    "windows_asset_version",
    "android_asset_version",
    "macos_asset_version",
    "ios_asset_version",
    "linux_asset_version",
)


class ManifestError(ValueError):
    pass


def _truth(value, name):
    if isinstance(value, bool):
        return value
    if value in ("true", "false"):
        return value == "true"
    raise ManifestError(f"{name} must be 'true' or 'false', got {value!r}")


def expected_assets(resolved, run_id=None, sha=None):
    """Validate resolver outputs and return the seven expected relative paths."""
    package_version = str(resolved.get("package_version", ""))
    build_number = str(resolved.get("build_number", ""))
    if not PACKAGE_VERSION_RE.fullmatch(package_version):
        raise ManifestError(
            f"package_version must have three numeric components, got {package_version!r}"
        )
    if not BUILD_NUMBER_RE.fullmatch(build_number):
        raise ManifestError(
            f"build_number must be a positive integer, got {build_number!r}"
        )

    versions = {}
    for key in PLATFORM_ASSET_KEYS:
        value = str(resolved.get(key, ""))
        if not value or value in (".", "..") or "/" in value or "\\" in value:
            raise ManifestError(f"{key} is missing or not a filename-safe version: {value!r}")
        versions[key] = value

    release_push = _truth(resolved.get("release_push", "false"), "release_push")
    prerelease = _truth(resolved.get("prerelease", "false"), "prerelease")
    tag_version = str(resolved.get("asset_version", ""))
    if release_push:
        match = ASSET_VERSION_RE.fullmatch(tag_version)
        if not match:
            raise ManifestError(
                "tag build asset_version must look like 1.5.0, 1.5.0-pre.1 or 1.5.0-rc.1, "
                f"got {tag_version!r}"
            )
        base_version, suffix = match.groups()
        if base_version != package_version:
            raise ManifestError(
                f"tag build asset_version {tag_version} does not match package_version {package_version}"
            )
        if prerelease != bool(suffix):
            raise ManifestError(
                f"prerelease flag {str(prerelease).lower()} disagrees with tag asset_version {tag_version}"
            )
        for key, value in versions.items():
            if value != tag_version:
                raise ManifestError(
                    f"{key} for a tag build must be {tag_version}, got {value}"
                )
    else:
        if tag_version:
            raise ManifestError(
                f"manual build must not have a tag asset_version, got {tag_version!r}"
            )
        if prerelease:
            raise ManifestError("manual build must not be marked as a prerelease")
        if run_id is not None:
            expected_windows = f"ci-{run_id}"
            if versions["windows_asset_version"] != expected_windows:
                raise ManifestError(
                    "windows_asset_version for a manual build must be "
                    f"{expected_windows}, got {versions['windows_asset_version']}"
                )
        elif not WINDOWS_CI_RE.fullmatch(versions["windows_asset_version"]):
            raise ManifestError(
                "windows_asset_version for a manual build must look like ci-<run-id>, "
                f"got {versions['windows_asset_version']!r}"
            )
        short_sha = None
        if sha is not None:
            short_sha = sha[:7].lower()
            if not re.fullmatch(r"[0-9a-f]{7}", short_sha):
                raise ManifestError(f"sha must start with at least seven hex digits, got {sha!r}")
        for key in (
            "android_asset_version",
            "macos_asset_version",
            "ios_asset_version",
        ):
            if short_sha is not None:
                expected_mobile = f"ci-{short_sha}"
                if versions[key] != expected_mobile:
                    raise ManifestError(
                        f"{key} for a manual build must be {expected_mobile}, got {versions[key]}"
                    )
            elif not MOBILE_CI_RE.fullmatch(versions[key]):
                raise ManifestError(
                    f"{key} for a manual build must look like ci-<short-sha>, got {versions[key]!r}"
                )
        if versions["linux_asset_version"] != package_version:
            raise ManifestError(
                "linux_asset_version for a manual build must equal "
                f"package_version {package_version}, got {versions['linux_asset_version']}"
            )

    windows = versions["windows_asset_version"]
    android = versions["android_asset_version"]
    macos = versions["macos_asset_version"]
    ios = versions["ios_asset_version"]
    linux = versions["linux_asset_version"]
    return [
        f"windows-installer/XDRemux-Windows-{windows}-Setup.exe",
        f"android-apk/XDRemux-Android-{android}.apk",
        f"macos-dmg/XDRemux-macOS-{macos}.dmg",
        f"ios-ipa/XDRemux-iOS-{ios}-unsigned.ipa",
        f"linux-x64-release/XDRemux-Linux-{linux}-x64.AppImage",
        f"linux-x64-release/XDRemux-Linux-{linux}-x64.tar.gz",
        f"linux-x64-release/XDRemux-Linux-{linux}-x64.sha256",
    ]


def check_release_manifest(dist_directory, resolved, run_id=None, sha=None):
    dist = Path(dist_directory)
    expected = expected_assets(resolved, run_id=run_id, sha=sha)
    if not dist.is_dir():
        raise ManifestError(f"downloaded artifact directory not found: {dist}")
    actual = sorted(
        path.relative_to(dist).as_posix()
        for path in dist.rglob("*")
        if path.is_file() or path.is_symlink()
    )
    expected_set = set(expected)
    actual_set = set(actual)
    problems = []
    for name in expected:
        if name not in actual_set:
            problems.append(f"missing: {name}")
    for name in actual:
        if name not in expected_set:
            problems.append(f"unexpected file: {name}")
    if problems:
        raise ManifestError(
            f"release manifest mismatch: expected {len(expected)} assets, "
            f"found {len(actual)} files\n  - " + "\n  - ".join(problems)
        )
    return {"checked": len(expected), "files": expected}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dist", default="dist")
    parser.add_argument("--package-version", required=True)
    parser.add_argument("--build-number", required=True)
    parser.add_argument("--asset-version", default="")
    parser.add_argument("--windows-asset-version", required=True)
    parser.add_argument("--android-asset-version", required=True)
    parser.add_argument("--macos-asset-version", required=True)
    parser.add_argument("--ios-asset-version", required=True)
    parser.add_argument("--linux-asset-version", required=True)
    parser.add_argument("--release-push", required=True)
    parser.add_argument("--prerelease", required=True)
    parser.add_argument("--run-id", default=os.environ.get("GITHUB_RUN_ID"))
    parser.add_argument("--sha", default=os.environ.get("GITHUB_SHA"))
    args = parser.parse_args(argv)
    resolved = {
        "package_version": args.package_version,
        "build_number": args.build_number,
        "asset_version": args.asset_version,
        "windows_asset_version": args.windows_asset_version,
        "android_asset_version": args.android_asset_version,
        "macos_asset_version": args.macos_asset_version,
        "ios_asset_version": args.ios_asset_version,
        "linux_asset_version": args.linux_asset_version,
        "release_push": args.release_push,
        "prerelease": args.prerelease,
    }
    try:
        result = check_release_manifest(args.dist, resolved, run_id=args.run_id, sha=args.sha)
    except (ManifestError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    print("Release manifest verified: seven of seven expected assets are present.")
    print(f"  package_version={args.package_version} build_number={args.build_number}")
    for name in result["files"]:
        print(f"  ok: {name}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
