#!/usr/bin/env python3
"""Resolve package, build-number and asset versions for release workflows."""

import argparse
import os
from pathlib import Path
import re
import sys


PUBSPEC_LINE_RE = re.compile(r"^version:\s*(\S+)\s*(?:#.*)?$", re.MULTILINE)
PACKAGE_VERSION_RE = re.compile(r"^\d+\.\d+\.\d+$")
BUILD_NUMBER_RE = re.compile(r"^[1-9][0-9]*$")
TAG_RE = re.compile(r"^v(\d+\.\d+\.\d+)((?:-(?:pre|rc)\.\d+)?)$")
ASSET_RE = re.compile(r"^(\d+\.\d+\.\d+)((?:-(?:pre|rc)\.\d+)?)$")


class VersionError(ValueError):
    pass


def read_pubspec_version(path):
    text = Path(path).read_text(encoding="utf-8")
    match = PUBSPEC_LINE_RE.search(text)
    if not match:
        raise VersionError(f"{path} does not contain a version line")
    raw = match.group(1)
    parts = raw.split("+")
    if len(parts) != 2:
        raise VersionError(
            f"pubspec version must look like 1.5.0+43, got {raw!r}"
        )
    package_version, build_number = parts
    if not PACKAGE_VERSION_RE.fullmatch(package_version):
        raise VersionError(
            f"pubspec package version must be three numeric components, got {package_version!r}"
        )
    if not BUILD_NUMBER_RE.fullmatch(build_number):
        raise VersionError(
            f"pubspec build number must be a positive integer, got {build_number!r}"
        )
    return package_version, build_number


def parse_release_tag(ref, package_version):
    tag = ref.removeprefix("refs/tags/")
    match = TAG_RE.fullmatch(tag)
    if not match:
        raise VersionError(
            "release tag must look like v1.5.0, v1.5.0-pre.1 or v1.5.0-rc.1, "
            f"got {tag!r}"
        )
    base_version, suffix = match.groups()
    if base_version != package_version:
        raise VersionError(
            f"release tag {tag!r} does not match pubspec package version {package_version}"
        )
    return base_version + suffix, bool(suffix)


def resolve_release(pubspec_path, event_name, ref, run_id, sha):
    package_version, build_number = read_pubspec_version(pubspec_path)
    release_push = event_name == "push" and ref.startswith("refs/tags/v")
    asset_version = ""
    prerelease = False
    if release_push:
        asset_version, prerelease = parse_release_tag(ref, package_version)

    windows_ci = f"ci-{run_id}"
    mobile_ci = f"ci-{sha[:7]}"
    return {
        "package_version": package_version,
        "build_number": build_number,
        "asset_version": asset_version,
        "windows_asset_version": asset_version or windows_ci,
        "android_asset_version": asset_version or mobile_ci,
        "macos_asset_version": asset_version or mobile_ci,
        "ios_asset_version": asset_version or mobile_ci,
        "linux_asset_version": asset_version or package_version,
        "release_push": str(release_push).lower(),
        "prerelease": str(prerelease).lower(),
    }


def resolve_linux(pubspec_path, requested_asset_version, requested_package_version, requested_build_number):
    package_version, build_number = read_pubspec_version(pubspec_path)
    if requested_package_version and requested_package_version != package_version:
        raise VersionError(
            f"requested package version {requested_package_version} does not match "
            f"pubspec package version {package_version}"
        )
    if requested_build_number and requested_build_number != build_number:
        raise VersionError(
            f"requested build number {requested_build_number} does not match "
            f"pubspec build number {build_number}"
        )

    asset_version = requested_asset_version.strip() or package_version
    match = ASSET_RE.fullmatch(asset_version)
    if not match:
        raise VersionError(
            "Linux asset version must look like 1.5.0, 1.5.0-pre.1 or 1.5.0-rc.1, "
            f"got {asset_version!r}"
        )
    base_version, suffix = match.groups()
    if base_version != package_version:
        raise VersionError(
            f"Linux asset version {asset_version} does not match pubspec package version {package_version}"
        )
    return {
        "package_version": package_version,
        "build_number": build_number,
        "asset_version": asset_version,
        "prerelease": str(bool(suffix)).lower(),
    }


def write_outputs(outputs, github_output):
    lines = [f"{key}={value}" for key, value in outputs.items()]
    rendered = "\n".join(lines)
    # Keep the resolution visible in workflow logs even though GITHUB_OUTPUT is
    # the machine-readable handoff to downstream jobs.
    print(rendered)
    if github_output:
        with open(github_output, "a", encoding="utf-8") as output_file:
            output_file.write(rendered + "\n")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("release", "linux"), default="release")
    parser.add_argument("--pubspec", default="apps/flutter/pubspec.yaml")
    parser.add_argument("--event-name", default=os.environ.get("GITHUB_EVENT_NAME", ""))
    parser.add_argument("--ref", default=os.environ.get("GITHUB_REF", ""))
    parser.add_argument("--run-id", default=os.environ.get("GITHUB_RUN_ID", "0"))
    parser.add_argument("--sha", default=os.environ.get("GITHUB_SHA", ""))
    parser.add_argument("--requested-asset-version", default=os.environ.get("REQUESTED_VERSION", ""))
    parser.add_argument("--requested-package-version", default=os.environ.get("REQUESTED_PACKAGE_VERSION", ""))
    parser.add_argument("--requested-build-number", default=os.environ.get("REQUESTED_BUILD_NUMBER", ""))
    parser.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT", ""))
    args = parser.parse_args(argv)

    try:
        if args.mode == "release":
            outputs = resolve_release(
                args.pubspec, args.event_name, args.ref, args.run_id, args.sha
            )
        else:
            outputs = resolve_linux(
                args.pubspec,
                args.requested_asset_version,
                args.requested_package_version,
                args.requested_build_number,
            )
    except VersionError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1

    write_outputs(outputs, args.github_output)
    return 0


if __name__ == "__main__":
    sys.exit(main())
